const String shamWebsiteUrl = 'https://app.shamtv.workers.dev/';
const String shamTelegramUrl = 'https://t.me/SHAMTVPLUS';
String shamInviteUrl(dynamic value) {
  final raw = value is Map ? value['url'] : value;
  return raw?.toString().trim() == shamTelegramUrl ? shamTelegramUrl : shamWebsiteUrl;
}
