import { createSaasSessionHandler } from './handler.js';
Deno.serve(createSaasSessionHandler({url:Deno.env.get('SUPABASE_URL'),key:Deno.env.get('SUPABASE_SERVICE_ROLE_KEY'),channelId:Deno.env.get('LINE_LOGIN_CHANNEL_ID')||'2011794866'}));
