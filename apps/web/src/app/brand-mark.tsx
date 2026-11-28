// The client company's logo, or its name when no logo is set. Plain <img>: the logo is served from this client's
// own storage, and differs per client, so it is not part of the app's optimised static images.
export type Brand = { name: string; logo: string | null };

export function BrandMark({ brand, className }: { brand: Brand; className?: string }) {
  return brand.logo ? (
    // eslint-disable-next-line @next/next/no-img-element
    <img src={brand.logo} alt={brand.name} className={className} />
  ) : (
    <span className="block text-center font-display text-lg leading-tight">{brand.name}</span>
  );
}
