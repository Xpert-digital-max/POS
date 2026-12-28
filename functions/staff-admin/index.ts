import {createStaffHandler} from './handler.js';
Deno.serve(createStaffHandler({url:Deno.env.get('SUPABASE_URL'),key:Deno.env.get('SUPABASE_SERVICE_ROLE_KEY'),channelId:Deno.env.get('LINE_LOGIN_CHANNEL_ID')||'2011794866'}));
