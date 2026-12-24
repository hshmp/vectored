/// Shared design tokens and icon registry for the Vectored site.
///
/// Palette follows Material Design 2 surfaces with the Dart brand blue accent.
abstract final class MdTheme {
  static const String primary = '#0175C2';
  static const String primaryDark = '#02569B';
  static const String primaryLight = '#4FC3F7';

  static const String lightThemeColor = '#FFFFFF';
  static const String darkThemeColor = '#1E1E1E';

  /// Alphabetically sorted icon list for Google Fonts `icon_names` subsetting.
  static const List<String> materialIcons = [
    'add',
    'arrow_downward',
    'arrow_drop_down',
    'arrow_forward',
    'arrow_upward',
    'bar_chart',
    'check',
    'chevron_left',
    'chevron_right',
    'close',
    'code',
    'content_copy',
    'dark_mode',
    'delete',
    'description',
    'download',
    'edit',
    'expand_more',
    'filter_list',
    'functions',
    'layers',
    'light_mode',
    'menu',
    'play_arrow',
    'refresh',
    'remove',
    'search',
    'sort',
    'speed',
    'table_chart',
    'tune',
    'upload_file',
  ];

  static String get fontsStylesheetUrl =>
      'https://fonts.googleapis.com/css2'
      '?family=Google+Sans+Flex:opsz,wght@9..144,300..700'
      '&family=JetBrains+Mono:wght@400;500;600'
      '&display=block';

  static String get materialSymbolsUrl =>
      'https://fonts.googleapis.com/css2'
      '?family=Material+Symbols+Rounded:opsz,wght,FILL,GRAD@20..24,400,0..1,0'
      '&icon_names=${materialIcons.join(',')}'
      '&display=block';
}
