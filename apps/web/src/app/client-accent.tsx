import type { Company } from "@/lib/company";

// The only client colours inside the dashboard (DESIGN.md): the accent and the highlight. parseCompany() only lets
// through #rrggbb values, so they are safe to place in a style rule.
export function ClientAccent({ company }: { company: Company }) {
  const css = `:root{--accent:${company.colors.accent};--highlight:${company.colors.highlight}}`;
  return <style dangerouslySetInnerHTML={{ __html: css }} />;
}
