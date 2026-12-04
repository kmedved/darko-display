import { defineConfig } from "vitest/config";

export default defineConfig({
  resolve: {
    // Node has no workerd built-ins; room.ts only needs the DurableObject base class.
    alias: { "cloudflare:workers": "/test/support/cloudflare-workers.ts" },
  },
  test: {
    include: ["test/**/*.test.ts"],
  },
});
