import { createCatalogHandler } from "./handler.js";
Deno.serve(createCatalogHandler({url:Deno.env.get("SUPABASE_URL"),key:Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")}));
