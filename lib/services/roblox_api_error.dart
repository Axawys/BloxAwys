enum RobloxFailure {
  invalidSession,
  csrfRejected,
  forbidden,
  securityChallenge,
  rateLimited,
  server,
  network,
  timeout,
  invalidResponse,
  missingTicket,
  unknown,
}

class RobloxApiException implements Exception {
  const RobloxApiException(
    this.category, {
    required this.operation,
    this.statusCode,
    this.retryAfter,
  });

  final RobloxFailure category;
  final String operation;
  final int? statusCode;
  final Duration? retryAfter;

  String get technicalDescription =>
      '${category.name}, HTTP ${statusCode ?? '-'}, operation $operation';

  String get userMessage => switch (category) {
    RobloxFailure.invalidSession =>
      'Сессия аккаунта недействительна. Войдите в Roblox заново.',
    RobloxFailure.csrfRejected => 'Roblox отклонил проверку CSRF (HTTP 403). Повторите запуск позже. Если ошибка сохранится, экспортируйте отчёт в настройках.',
    RobloxFailure.forbidden => 'Roblox отказал в доступе (HTTP 403). Проверьте этот аккаунт на roblox.com. Если ошибка сохранится, экспортируйте отчёт в настройках.',
    RobloxFailure.securityChallenge => 'Roblox требует дополнительную проверку безопасности. Войдите под этим аккаунтом на roblox.com и пройдите проверку в официальном интерфейсе Roblox.',
    RobloxFailure.rateLimited =>
      retryAfter == null || retryAfter == Duration.zero
          ? 'Roblox ограничил частоту запросов (HTTP 429). Повторите попытку позже.'
          : 'Roblox ограничил частоту запросов (HTTP 429). Подождите ${retryAfter!.inSeconds} сек. перед новой попыткой.',
    RobloxFailure.server =>
      'Ошибка серверов Roblox (HTTP $statusCode). Повторите попытку позже.',
    RobloxFailure.network =>
      'Не удалось подключиться к Roblox. Проверьте подключение к интернету.',
    RobloxFailure.timeout =>
      'Roblox не ответил вовремя. Повторите попытку позже.',
    RobloxFailure.invalidResponse => 'Roblox вернул ответ в неожиданном формате. Если ошибка сохранится, экспортируйте отчёт в настройках.',
    RobloxFailure.missingTicket => 'Roblox ответил без тикета запуска (HTTP 200). Если ошибка сохранится, экспортируйте отчёт в настройках.',
    RobloxFailure.unknown when statusCode == null => 'Не удалось выполнить запрос Roblox. Если ошибка сохранится, экспортируйте отчёт в настройках.',
    RobloxFailure.unknown =>
      'Не удалось выполнить запрос Roblox (HTTP $statusCode). Если ошибка сохранится, экспортируйте отчёт в настройках.',
  };

  @override
  String toString() => userMessage;
}

class RobloxAuthException extends RobloxApiException {
  const RobloxAuthException({required super.operation})
    : super(RobloxFailure.invalidSession, statusCode: 401);
}
