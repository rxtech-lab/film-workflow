import { pageCopy } from "@/lib/i18n/web";
import { desc, eq } from "drizzle-orm";
import { requirePageUser } from "@/lib/auth";
import { db } from "@/lib/db";
import { deviceSessions } from "@/lib/db/schema";

export default async function DashboardPage({ params }: PageProps<"/[lang]/dashboard">) {
  const { tr, lang } = pageCopy((await params).lang);
  const user = await requirePageUser(lang);
  const devices = await db.select().from(deviceSessions)
    .where(eq(deviceSessions.userId, user.id))
    .orderBy(desc(deviceSessions.lastSeenAt))
    .limit(8);

  return (
    <div className="mx-auto max-w-5xl">
      <h1 className="text-4xl font-semibold">{tr("Welcome back, {name}.", { name: user.name })}</h1>
      <section className="mt-8 rounded-2xl border border-line bg-surface p-6">
        <h2 className="text-xl font-semibold">{tr("Signed-in devices")}</h2>
        <div className="mt-5 grid gap-3">
          {devices.length ? devices.map((device) => (
            <div key={device.id} className="flex justify-between rounded-xl bg-elevated px-4 py-3 text-sm">
              <span>{device.deviceName || device.platform}</span>
              <span className="text-muted">{device.appVersion || tr("Unknown version")}</span>
            </div>
          )) : <p className="text-sm text-muted">{tr("No desktop app has checked in yet.")}</p>}
        </div>
      </section>
    </div>
  );
}
