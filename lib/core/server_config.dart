class ServerConfig {
  static const fixedUrl = String.fromEnvironment('BCN_SERVER_URL');
  static bool get isLocked => fixedUrl.isNotEmpty;

  static Uri parse(String value) {
    final uri = Uri.tryParse(value.trim());
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        (uri.path.isNotEmpty && uri.path != '/')) {
      throw const FormatException('Enter a valid HTTPS site URL without a path.');
    }
    return uri.replace(path: '/');
  }
}
