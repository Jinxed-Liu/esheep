-- Run transactionally. Profile fields survive purpose changes. Existing clients
-- replay the compact non-field event state byte-for-byte, including later patches.
alter table esheep_cloud.streams add column profile_event_state jsonb;
comment on column esheep_cloud.streams.profile_event_state is
  'V2 replay state covered by content_digest for mixed sheep profiles. NULL uses canonical_state.';

create function esheep_cloud.profile_state_v2(wire jsonb, versions jsonb)
returns jsonb language sql immutable strict set search_path = '' as $$
  select coalesce(jsonb_object_agg(k, v -> 'value'), '{}'::jsonb) || wire
  from jsonb_each(versions) f(k,v)
$$;
revoke all on function esheep_cloud.profile_state_v2(jsonb,jsonb) from public, anon, authenticated;

-- Use the installed functions (including prior guards). Fail closed on drift.
do $migration$
declare
  fn regprocedure;
  body text;
  old_text text;
  new_text text;
  rec text;
  i int;
begin
  for i in 1..4 loop
    fn := (case i
      when 1 then 'esheep_cloud.process_command_v2(uuid,integer,uuid,jsonb)'
      when 2 then 'public.esheep_cloud_resolve_verified_attention_v2(uuid,uuid,integer,uuid,uuid,text,text,uuid,uuid,bigint,text)'
      when 3 then 'esheep_cloud.farm_integrity_report_v2(uuid,integer)'
      when 4 then 'esheep_cloud.build_snapshot_v2(uuid,integer,integer)'
    end)::regprocedure;
    body := pg_get_functiondef(fn);
    if i in (1,2) then
      old_text := 'v_before_digest := v_stream.content_digest;';
      if array_length(string_to_array(body,old_text),1) <> 2 then
        raise exception 'unexpected stream load in %',fn;
      end if;
      body := replace(body,old_text,old_text || E'\n  v_stream.canonical_state := coalesce(v_stream.profile_event_state, v_stream.canonical_state);');
      foreach rec in array (case when i=1 then array['v_stream','v_secondary_stream'] else array['v_stream'] end) loop
        old_text := 'canonical_state = ' || rec || '.canonical_state,';
        new_text := format($patch$profile_event_state = case
          when %1$s.stream_type = 'sheepProfile' and %1$s.canonical_state ? 'lastCommandKind'
            and %1$s.field_versions <> '{}'::jsonb then %1$s.canonical_state end,
        canonical_state = case
          when %1$s.stream_type = 'sheepProfile' and %1$s.canonical_state ? 'lastCommandKind'
            and %1$s.field_versions <> '{}'::jsonb
          then esheep_cloud.profile_state_v2(%1$s.canonical_state, %1$s.field_versions)
          else %1$s.canonical_state end,$patch$,rec);
        if array_length(string_to_array(body,old_text),1) <> 2 then
          raise exception 'unexpected stream write in %',fn;
        end if;
        body := replace(body,old_text,new_text);
      end loop;
    else
      if i=3 then
        old_text := 'and stream.content_digest <> esheep_cloud.json_digest(stream.canonical_state);';
        new_text := $patch$and (
      stream.content_digest <> esheep_cloud.json_digest(coalesce(stream.profile_event_state,stream.canonical_state))
      or (stream.profile_event_state is not null and (
        stream.stream_type <> 'sheepProfile'
        or not (stream.profile_event_state ? 'lastCommandKind')
        or stream.canonical_state is distinct from
           esheep_cloud.profile_state_v2(stream.profile_event_state,stream.field_versions)
      ))
    );$patch$;
      else
        old_text := '''canonical_state'', stream.canonical_state,';
        new_text := '''canonical_state'', coalesce(stream.profile_event_state,stream.canonical_state),';
      end if;
      if array_length(string_to_array(body,old_text),1) <> 2 then
        raise exception 'unexpected read in %',fn;
      end if;
      body := replace(body,old_text,new_text);
    end if;
    execute body;
  end loop;
end
$migration$;
