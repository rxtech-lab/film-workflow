import Image from "next/image";
import type { pageCopy } from "@/lib/i18n/web";
import { scenes, stillSize } from "./film-script";
import styles from "./home.module.css";

const shown = ["timeline", "storyboard", "three", "captions", "sound", "live"];

/** The app itself, after the film. Without motion, the film's own section shows these instead. */
export function Screenshots({ tr }: { tr: ReturnType<typeof pageCopy>["tr"] }) {
  return (
    <section className={styles.shots}>
      <h2>{tr("See it in the app.")}</h2>
      <div className={styles.sheet}>
        {shown.map(id => {
          const { still, alt, title } = scenes.find(scene => scene.id === id)!;
          return (
            <figure key={id}>
              <Image src={still} alt={tr(alt)} unoptimized {...stillSize(still)} />
              <figcaption>{tr(title)}</figcaption>
            </figure>
          );
        })}
      </div>
    </section>
  );
}
