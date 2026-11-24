/// Results concern retained home section requests only, never a whole source.
enum HomeFailureRetryStatus { unavailable, busy, stale, completed, failed }

class HomeFailureRetryResult {
  const HomeFailureRetryResult(
    this.status, {
    this.attempted = 0,
    this.succeeded = 0,
    this.failed = 0,
  });

  final HomeFailureRetryStatus status;
  final int attempted;
  final int succeeded;
  final int failed;

  String get message => switch (status) {
    HomeFailureRetryStatus.unavailable => '没有可重试的首页失败项，请回到此源首页查看原请求。',
    HomeFailureRetryStatus.busy => '此源的首页失败项正在重试。',
    HomeFailureRetryStatus.stale =>
      '首页或源配置已变化：已完成 $succeeded 个成功请求、$failed 个失败请求；其余结果未写入，请回到此源首页重试。',
    HomeFailureRetryStatus.completed =>
      '已重试 $attempted 个首页失败项：$succeeded 个请求成功，$failed 个仍失败。其他操作的请求记录独立保留。',
    HomeFailureRetryStatus.failed => '未能确认当前源状态，请稍后重试。',
  };
}

typedef HomeFailureRetry = Future<HomeFailureRetryResult> Function(
  String providerId,
);
