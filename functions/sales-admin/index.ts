import "./report-core.js";
import "./category-core.js";
import { createSalesHandler } from './handler.js';
Deno.serve(createSalesHandler({url:Deno.env.get('SUPABASE_URL'),key:Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')}));
