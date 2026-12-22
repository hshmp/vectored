import 'package:jaspr/jaspr.dart';
import 'package:jaspr_router/jaspr_router.dart';

import 'components/md_shell.dart';
import 'pages/benchmarks_page.dart';
import 'pages/docs_page.dart';
import 'pages/home_page.dart';
import 'pages/playground_page.dart';

@client
class App extends StatelessComponent {
  const App({super.key});

  @override
  Iterable<Component> build(BuildContext context) sync* {
    yield Router(
      routes: [
        ShellRoute(
          builder: (context, state, child) => MdShell(
            currentPath: state.location,
            child: child,
          ),
          routes: [
            Route(
              path: '/',
              title: 'Vectored',
              builder: (context, state) => const HomePage(),
            ),
            Route(
              path: '/playground',
              title: 'Playground - Vectored',
              builder: (context, state) => const PlaygroundPage(),
            ),
            Route(
              path: '/benchmarks',
              title: 'Benchmarks - Vectored',
              builder: (context, state) => const BenchmarksPage(),
            ),
            Route(
              path: '/docs',
              title: 'Docs - Vectored',
              builder: (context, state) => const DocsPage(),
            ),
          ],
        ),
      ],
    );
  }
}
