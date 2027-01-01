import { t } from "@/lib/i18n/messages";
import { requestLocale } from "@/lib/i18n/request";

export default async function NotFound() {
  return <main className="grid flex-1 place-items-center p-8 text-center text-lg">{t(await requestLocale(), "error.live.notFound")}</main>;
}
