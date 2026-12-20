/// The smallest input, in bytes, that readers split across a worker pool;
/// smaller inputs read faster on one core. Not exported: tests lower it.
int poolReadThreshold = 1 << 22;
