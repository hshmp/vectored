/// Server/VM stub for theme state during static pre-rendering.
bool readIsDarkTheme() => false;

void applyThemePreference({
  required bool dark,
  double? originX,
  double? originY,
}) {}

void listenSystemTheme(void Function(bool isDark) onChange) {}

void releasePageEnter() {}
