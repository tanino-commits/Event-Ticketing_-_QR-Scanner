import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.49.1';

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const respond = (body: unknown, status = 200) => new Response(JSON.stringify(body), {
  status, headers: { ...corsHeaders, 'Content-Type': 'application/json' },
});

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders });
  if (req.method !== 'POST') return respond({ error: 'Method not allowed' }, 405);
  const authorization = req.headers.get('Authorization');
  const url = Deno.env.get('SUPABASE_URL');
  const anonKey = Deno.env.get('SUPABASE_ANON_KEY');
  const serviceKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');
  if (!authorization || !url || !anonKey || !serviceKey) return respond({ error: 'Staff provisioning is not configured.' }, 503);

  // Validate the caller with the public client; only then use the service key server-side.
  const caller = createClient(url, anonKey, { global: { headers: { Authorization: authorization } }, auth: { persistSession: false } });
  const { data: { user }, error: userError } = await caller.auth.getUser();
  if (userError || !user) return respond({ error: 'Sign in again to continue.' }, 401);
  const { data: profile, error: profileError } = await caller.from('profiles').select('role,active').eq('id', user.id).maybeSingle();
  if (profileError || profile?.role !== 'admin' || profile.active !== true) return respond({ error: 'Administrator access required.' }, 403);

  let input: { name?: string; email?: string };
  try { input = await req.json(); } catch { return respond({ error: 'Invalid request body.' }, 400); }
  const name = input.name?.trim();
  const email = input.email?.trim().toLowerCase();
  if (!name || name.length > 100 || !email || email.length > 254 || !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) {
    return respond({ error: 'Enter a valid staff name and email address.' }, 400);
  }

  const service = createClient(url, serviceKey, { auth: { persistSession: false, autoRefreshToken: false } });
  const bytes = crypto.getRandomValues(new Uint8Array(24));
  const temporaryPassword = `G${Array.from(bytes, b => b.toString(16).padStart(2, '0')).join('')}!a9`;
  const { data, error } = await service.auth.admin.createUser({
    email, password: temporaryPassword, email_confirm: true, user_metadata: { name },
  });
  if (error || !data.user) return respond({ error: error?.message || 'Could not create the staff account.' }, 400);
  const { error: updateError } = await service.from('profiles').update({ display_name: name, role: 'scanner', active: true }).eq('id', data.user.id);
  const { error: auditError } = await service.from('audit_log').insert({
    actor_id: user.id, action: 'staff.created', entity: 'profile', entity_id: data.user.id,
    details: { name },
  });
  if (updateError || auditError) {
    await service.auth.admin.deleteUser(data.user.id);
    return respond({ error: 'Could not configure and audit the scanner profile. No account was kept.' }, 500);
  }
  return respond({ email, temporary_password: temporaryPassword });
});
