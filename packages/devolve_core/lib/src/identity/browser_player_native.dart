import '../records/public_records.dart';

Uri? hostedRealtimeOrigin() => null;
Uri? hostedPageUrl() => null;

bool completePlayerOAuthCallback() => false;

Future<PlayerSession>? signInBrowserPlayer(
  String handle, {
  required Uri appView,
  Uri? clientId,
  Uri? plcDirectory,
}) => null;

void closeBrowserPlayer(PlayerSession? player) {}
