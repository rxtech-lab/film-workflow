import { AccountShell } from "@/components/account-shell";
import { requirePageUser } from "@/lib/auth";

export default async function AccountLayout({ children }: { children: React.ReactNode }) {
  const user = await requirePageUser();
  return <AccountShell user={user}>{children}</AccountShell>;
}
