// The one Vite API the tests use (vite/client's types would pull in DOM/Node globals).
interface ImportMeta {
  glob<T = unknown>(
    pattern: string | string[],
    options: { eager: true; import?: string; query?: string },
  ): Record<string, T>;
}
