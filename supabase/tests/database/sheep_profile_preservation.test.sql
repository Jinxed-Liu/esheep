begin;
create extension if not exists pgtap with schema extensions;
set search_path=public,extensions;
select plan(5);

-- Version entries survive even though a purpose event has a compact wire state.
create temp table profile_example as
select '{"lastCommandKind":"care.sheep.setPurpose","eventCount":2}'::jsonb wire,
  '{"earTag":{"value":{"type":"string","value":"TEST"}},"sex":{"value":{"type":"string","value":"ewe"}},"note":{"value":{"type":"null"}}}'::jsonb versions;
select is(esheep_cloud.profile_state_v2(wire,versions)#>>'{earTag,value}', 'TEST',
  'purpose preserves tag') from profile_example;
select is(esheep_cloud.profile_state_v2(wire,versions)#>>'{sex,value}', 'ewe',
  'purpose preserves sex') from profile_example;
select is(esheep_cloud.profile_state_v2(wire,versions)->'note', '{"type":"null"}'::jsonb,
  'an explicit clear remains cleared') from profile_example;
select is(esheep_cloud.profile_state_v2(wire || '{"note":{"type":"string","value":"new"}}',versions)
  #>>'{note,value}', 'new', 'an existing wire field cannot be overwritten by an older version') from profile_example;
select is(esheep_cloud.profile_state_v2(wire,versions) - array['earTag','sex','note'],
  wire, 'the original event metadata is preserved') from profile_example;
select * from finish();
rollback;
