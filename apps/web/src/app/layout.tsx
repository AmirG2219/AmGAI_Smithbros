import type { Metadata } from "next";
import { getCompany } from "@/lib/company";
import { Cormorant_Garamond, DM_Sans } from "next/font/google";
import "./globals.css";

const serif = Cormorant_Garamond({
  variable: "--font-serif-face",
  subsets: ["latin"],
  weight: ["400", "500", "600"],
});

const sans = DM_Sans({
  variable: "--font-sans-face",
  subsets: ["latin"],
});

export async function generateMetadata(): Promise<Metadata> {
  const { shortName, name } = await getCompany();
  return { title: `${shortName} Command Centre`, description: `${name} admin dashboard` };
}

export default function RootLayout({ children }: LayoutProps<"/">) {
  return (
    <html
      lang="en"
      suppressHydrationWarning
      className={`${serif.variable} ${sans.variable} h-full antialiased`}
    >
      <body className="min-h-full flex flex-col">{children}</body>
    </html>
  );
}
