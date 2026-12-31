/** Two cuts in a strip of film form the F. */
export function Mark({ size = 30 }: { size?: number }) {
  return (
    <svg width={size} height={size} viewBox="0 0 32 32" fill="#ffb020" aria-hidden="true">
      <path d="M7 3h24l-5.5 7H1.5zM7 13h17l-5.5 7h-17zM1.5 23H13l-5.5 7h-6z" />
    </svg>
  );
}
