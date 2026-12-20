/// Все пути API в одном месте. Если в вашем backend они отличаются —
/// поправьте здесь (сверьтесь с http://localhost:8000/docs).
class ApiPaths {
  const ApiPaths._();

  static const devices = '/devices';
  static String device(String id) => '/devices/$id';
  static String telemetry(String id) => '/devices/$id/telemetry';
  static String commands(String id) => '/devices/$id/commands';

  // Lab 9: ряд для графика (агрегаты, auto-bucket, прореживание)
  static String telemetrySeries(String id) => '/devices/$id/telemetry/series';

  // Lab 10: provisioning и конфигурация (desired/reported)
  static const claim = '/devices/claim';
  static String unclaim(String id) => '/devices/$id/claim';
  static String config(String id) => '/devices/$id/config';
  static String command(String id, String commandId) =>
      '/devices/$id/commands/$commandId';

  static const authRegister = '/auth/register';
  static const authLogin = '/auth/login';
  static const authRefresh = '/auth/refresh';
  static const authLogout = '/auth/logout';
  static const authLogoutAll = '/auth/logout-all';
  static const authMe = '/auth/me';
  static const authSessions = '/auth/sessions';

  static bool isAuthPath(String path) => path.contains('/auth/');
}
