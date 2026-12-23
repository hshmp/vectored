import 'package:jaspr/jaspr.dart';
import 'package:jaspr_router/jaspr_router.dart';

import '../theme/site_base.dart';
import '../theme/theme_controller.dart';
import 'github_icon.dart';
import 'md_button.dart';
import 'md_icon.dart';
import 'md_ripple.dart';

class _NavDestination {
  final String path;
  final String label;
  final String icon;

  const _NavDestination(this.path, this.label, this.icon);
}

const _destinations = [
  _NavDestination('/', 'Overview', 'table_chart'),
  _NavDestination('/playground', 'Playground', 'play_arrow'),
  _NavDestination('/benchmarks', 'Benchmarks', 'bar_chart'),
  _NavDestination('/docs', 'Docs', 'description'),
];

/// Material Design 2 application shell with Top App Bar, theme toggle, and drawer.
class MdShell extends StatefulComponent {
  final String currentPath;
  final Component child;

  const MdShell({
    required this.currentPath,
    required this.child,
    super.key,
  });

  @override
  State<MdShell> createState() => _MdShellState();
}

class _MdShellState extends State<MdShell> {
  bool _drawerOpen = false;
  bool _isDark = false;
  int _routeChangeCount = 0;

  @override
  void initState() {
    super.initState();
    initMdRipple();
    _isDark = readIsDarkTheme();
    releasePageEnter();
    listenSystemTheme((dark) {
      if (mounted && _isDark != dark) {
        setState(() => _isDark = dark);
      }
    });
  }

  @override
  void didUpdateComponent(MdShell oldComponent) {
    super.didUpdateComponent(oldComponent);
    if (oldComponent.currentPath != component.currentPath) {
      _routeChangeCount++;
    }
  }

  void _toggleTheme() {
    final next = !_isDark;
    applyThemePreference(dark: next);
    setState(() => _isDark = next);
  }

  bool _isActive(String path) {
    final current = component.currentPath;
    if (path == '/') {
      return current == '/' || current.isEmpty;
    }
    return current == path || current.startsWith('$path/');
  }

  void _closeDrawer() {
    if (_drawerOpen) {
      setState(() => _drawerOpen = false);
    }
  }

  @override
  Iterable<Component> build(BuildContext context) sync* {
    yield div(classes: 'md-shell', [
      header(classes: 'md-appbar', [
        div(classes: 'md-appbar__inner', [
          MdButton(
            icon: 'menu',
            variant: MdButtonVariant.icon,
            tooltip: 'Open navigation',
            classes: 'md-mobile-menu-btn',
            onPressed: () => setState(() => _drawerOpen = true),
          ),
          Link(
            to: sitePath('/'),
            classes: 'md-brand md-ripple-host',
            child: span([text('Vectored')]),
          ),
          nav(classes: 'md-nav', attributes: {'aria-label': 'Primary'}, [
            for (final item in _destinations)
              Link(
                to: sitePath(item.path),
                classes: [
                  'md-nav__link',
                  'md-ripple-host',
                  if (_isActive(item.path)) 'md-nav__link--active',
                ].join(' '),
                child: span(
                  styles: Styles(raw: {
                    'display': 'inline-flex',
                    'align-items': 'center',
                    'gap': '7px',
                  }),
                  [
                    MdIcon(item.icon, size: 18),
                    text(item.label),
                  ],
                ),
              ),
          ]),
          div(classes: 'md-appbar__spacer', []),
          div(classes: 'md-appbar__actions', [
            button(
              type: ButtonType.button,
              classes: 'md-btn md-btn--icon md-ripple-host md-theme-toggle',
              attributes: {
                'title': _isDark ? 'Switch to light theme' : 'Switch to dark theme',
                'aria-label': 'Toggle light and dark theme',
              },
              events: {'click': (_) => _toggleTheme()},
              const [
                MdIcon('light_mode', size: 20, classes: 'theme-icon-dark'),
                MdIcon('dark_mode', size: 20, classes: 'theme-icon-light'),
              ],
            ),
            a(
              href: 'https://github.com/hshmp/vectored',
              target: Target.blank,
              attributes: {'rel': 'noopener noreferrer'},
              classes: 'md-btn md-btn--outlined md-github-btn md-ripple-host',
              [
                const GitHubIcon(size: 18),
                span(classes: 'md-btn__label', [text('GitHub')]),
              ],
            ),
          ]),
        ]),
      ]),
      div(
        classes: _drawerOpen
            ? 'md-drawer-backdrop md-drawer-backdrop--open'
            : 'md-drawer-backdrop',
        events: {'click': (_) => _closeDrawer()},
        [],
      ),
      aside(
        classes: _drawerOpen ? 'md-drawer md-drawer--open' : 'md-drawer',
        [
          div(classes: 'md-drawer__header', [
            span(
              styles: Styles(raw: {'font-weight': '600', 'font-size': '18px'}),
              [text('Vectored')],
            ),
            MdButton(
              icon: 'close',
              variant: MdButtonVariant.icon,
              tooltip: 'Close navigation',
              onPressed: _closeDrawer,
            ),
          ]),
          for (final item in _destinations)
            Link(
              to: sitePath(item.path),
              classes: [
                'md-drawer__item',
                'md-ripple-host',
                if (_isActive(item.path)) 'md-drawer__item--active',
              ].join(' '),
              child: span(
                styles: Styles(raw: {
                  'display': 'inline-flex',
                  'align-items': 'center',
                  'gap': '12px',
                  'width': '100%',
                }),
                events: {'click': (_) => _closeDrawer()},
                [
                  MdIcon(item.icon, size: 20),
                  text(item.label),
                ],
              ),
            ),
        ],
      ),
      main_(
        classes: _isActive('/docs') ? 'md-main md-main--docs' : 'md-main',
        [
          div(
            key: ValueKey('route-$_routeChangeCount'),
            classes: _routeChangeCount > 0 ? 'md-route-enter' : null,
            [component.child],
          ),
        ],
      ),
      footer(classes: 'md-footer', [
        div(classes: 'md-footer__inner', [
          span([text('Vectored running on Jaspr and Dart WebAssembly')]),
          span([text('hshmp.github.io/vectored')]),
        ]),
      ]),
    ]);
  }
}
