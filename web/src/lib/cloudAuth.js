import { createClient } from "@supabase/supabase-js";
import { isSupabaseConfigured, supabaseBrowserConfiguration } from "./supabaseConfig.js";
import { createCloudFetch } from "./cloudTransport.js";
import { createVerifiedUserHandoff } from "./verifiedUserHandoff.js";

export const { url, publishableKey } = supabaseBrowserConfiguration;
export const cloudFetch = isSupabaseConfigured
  ? createCloudFetch({ supabaseURL: url, siteOrigin: window.location.origin })
  : null;

const browserClientKey = "__esheepnextSupabaseClient";

export const supabase = isSupabaseConfigured
  ? globalThis[browserClientKey] ?? (globalThis[browserClientKey] = createClient(url, publishableKey, {
      auth: {
        autoRefreshToken: true,
        detectSessionInUrl: true,
        persistSession: true,
      },
      global: {
        fetch: cloudFetch,
        headers: { "x-client-info": "esheepplus-web/0.1" },
      },
    }))
  : null;

export const verifiedUserHandoff = createVerifiedUserHandoff(async () => {
  if (!supabase) return null;
  const { data, error } = await supabase.auth.getUser();
  if (error) {
    if (error.name === "AuthSessionMissingError") return null;
    throw error;
  }
  return data.user ?? null;
});

export async function getVerifiedUser() {
  return verifiedUserHandoff.verify();
}

export async function getAssistantAccessToken() {
  if (!supabase) throw new Error("Supabase 尚未配置。");
  // The assistant gateway and container verify this token server-side. A third
  // getUser round trip in the browser adds latency without authorizing anything.
  const { data, error } = await supabase.auth.getSession();
  if (error) throw error;
  if (!data.session?.access_token || !data.session.user?.id) {
    throw new Error("登录状态已失效，请重新登录。");
  }
  return data.session.access_token;
}

export function watchAuth(callback) {
  if (!supabase) return () => {};
  const { data } = supabase.auth.onAuthStateChange((event, session) => {
    verifiedUserHandoff.observeIdentity(event === "SIGNED_OUT" ? null : session?.user?.id);
    callback({ event, session });
  });
  return () => data.subscription.unsubscribe();
}

export async function signInWithPassword(email, password) {
  if (!supabase) throw new Error("Supabase 尚未配置。");
  const { data, error } = await supabase.auth.signInWithPassword({
    email: email.trim().toLowerCase(),
    password,
  });
  if (error) throw error;
  return data.user;
}

export async function signUpWithPassword({ displayName, email, password }) {
  if (!supabase) throw new Error("Supabase 尚未配置。");
  const normalizedEmail = email.trim().toLowerCase();
  const normalizedDisplayName = displayName.trim();
  const redirectTo = `${window.location.origin}${window.location.pathname}`;
  const { data, error } = await supabase.auth.signUp({
    email: normalizedEmail,
    password,
    options: {
      emailRedirectTo: redirectTo,
      data: { display_name: normalizedDisplayName },
    },
  });
  if (error) throw error;
  if (data.session && data.user && normalizedDisplayName) {
    const { error: profileError } = await supabase
      .from("profiles")
      .update({ display_name: normalizedDisplayName, updated_at: new Date().toISOString() })
      .eq("user_id", data.user.id);
    if (profileError) throw profileError;
  }
  return { user: data.user ?? null, verificationRequired: !data.session };
}

export async function signInWithApple() {
  if (!supabase) throw new Error("Supabase 尚未配置。");

  const redirectTo = `${window.location.origin}${window.location.pathname}`;
  const { data, error } = await supabase.auth.signInWithOAuth({
    provider: "apple",
    options: { redirectTo },
  });
  if (error) throw error;
  return data;
}

export async function signOut() {
  if (!supabase) return;
  verifiedUserHandoff.invalidate();
  const { clearCloudV2Cache } = await import("./cloudV2Checkpoint.js");
  await clearCloudV2Cache();
  const { error } = await supabase.auth.signOut({ scope: "local" });
  if (error) throw error;
}
