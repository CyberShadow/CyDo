import type { Theme } from "../useTheme";
import sunIcon from "../icons/sun.svg?raw";
import moonIcon from "../icons/moon.svg?raw";

export function ThemeToggle({
  theme,
  onToggle,
}: {
  theme: Theme;
  onToggle: () => void;
}) {
  return (
    <button
      class="theme-toggle"
      onClick={onToggle}
      title={`Switch to ${theme === "dark" ? "light" : "dark"} theme`}
    >
      <span
        class="action-icon"
        dangerouslySetInnerHTML={{
          __html: theme === "dark" ? sunIcon : moonIcon,
        }}
      />
    </button>
  );
}
