import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/ai_gateway_service.dart';
import '../services/notification_service.dart';
import '../services/secure_credential_storage.dart';
import '../services/server_contracts.dart';
import '../theme/app_theme.dart';
import '../widgets/desktop_window_bar.dart';

class SettingsProvider extends ChangeNotifier {
  SettingsProvider({SecureCredentialStorage? secureStorage})
    : _secureStorage = secureStorage ?? SecureCredentialStorage();

  static const String defaultAiApiUrl =
      'https://api.deepseek.com/chat/completions';
  static const String defaultAiModelName = 'deepseek-chat';

  final SecureCredentialStorage _secureStorage;

  /// 支持在正式打包时通过 `--dart-define=SUPABASE_URL=...` 与
  /// `--dart-define=SUPABASE_ANON_KEY=...` 注入官方云端地址，不将真实密钥硬编码进仓库。
  static const String envSupabaseUrl = String.fromEnvironment('SUPABASE_URL');
  static const String envSupabaseAnonKey = String.fromEnvironment(
    'SUPABASE_ANON_KEY',
  );

  ThemeMode _themeMode = ThemeMode.light;
  bool _showWeekends = true;
  bool _showNonCurrentWeekCourses = false;
  AiRouteMode _aiRouteMode = envSupabaseUrl.isNotEmpty
      ? AiRouteMode.serverManaged
      : AiRouteMode.customApiKey;
  String _ocrApiUrl = defaultAiApiUrl;
  String _ocrApiKey = '';
  String _ocrModelName = defaultAiModelName;
  String _supabaseUrl = envSupabaseUrl;
  String _supabaseAnonKey = envSupabaseAnonKey;
  bool _aiConsentServerManaged = false;
  bool _aiConsentCustomApiKey = false;
  bool _aiShareWorkspaceContext = true;
  bool _desktopRemindersEnabled = true;
  bool _minimizeToTray = false;
  bool _semesterStartConfirmed = false;
  AppFontPreset _fontPreset = AppFontPreset.editorialSerif;
  bool _initialized = false;
  bool _disposed = false;
  // 克制的编辑感赤陶暖棕作为默认主强调色（用户可在设置里随时切换）
  Color _seedColor = const Color(0xFFC6613F);
  SharedPreferences? _prefs;

  void _safeNotify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  ThemeMode get themeMode => _themeMode;
  bool get showWeekends => _showWeekends;
  bool get showNonCurrentWeekCourses => _showNonCurrentWeekCourses;
  AiRouteMode get aiRouteMode => _aiRouteMode;
  String get ocrApiUrl => _ocrApiUrl;
  String get ocrApiKey => _ocrApiKey;
  String get ocrModelName => _ocrModelName;
  String get supabaseUrl => _supabaseUrl;
  String get supabaseAnonKey => _supabaseAnonKey;
  bool get aiConsentServerManaged => _aiConsentServerManaged;
  bool get aiConsentCustomApiKey => _aiConsentCustomApiKey;
  bool get aiShareWorkspaceContext => _aiShareWorkspaceContext;
  bool get desktopRemindersEnabled => _desktopRemindersEnabled;
  bool get minimizeToTray => _minimizeToTray;
  bool get semesterStartConfirmed => _semesterStartConfirmed;
  AppFontPreset get fontPreset => _fontPreset;
  bool get hasBuiltInCloudServerConfig =>
      envSupabaseUrl.trim().isNotEmpty && envSupabaseAnonKey.trim().isNotEmpty;
  bool get isUsingBuiltInCloudServerConfig =>
      hasBuiltInCloudServerConfig &&
      _supabaseUrl.trim().replaceAll(RegExp(r'/+$'), '') ==
          envSupabaseUrl.trim().replaceAll(RegExp(r'/+$'), '') &&
      _supabaseAnonKey.trim() == envSupabaseAnonKey.trim();
  bool get hasCloudServerConfig =>
      _supabaseUrl.trim().isNotEmpty && _supabaseAnonKey.trim().isNotEmpty;
  bool get initialized => _initialized;
  Color get seedColor => _seedColor;

  /// 当前路由模式下是否已获得用户显式数据外发授权（P1-20）。
  bool hasAiDataConsentFor(AiRouteMode mode) {
    return switch (mode) {
      AiRouteMode.serverManaged => _aiConsentServerManaged,
      AiRouteMode.customApiKey => _aiConsentCustomApiKey,
    };
  }

  /// 返回当前 AI 请求实际接收方的可读描述（用于发送前告知与设置页展示）。
  String describeAiRecipient([AiRouteMode? mode]) {
    final targetMode = mode ?? _aiRouteMode;
    if (targetMode == AiRouteMode.serverManaged) {
      final host = Uri.tryParse(_supabaseUrl.trim())?.host ?? '';
      return host.isNotEmpty
          ? '官方托管 AI 代理（$host → 托管上游模型）'
          : '官方托管 AI 代理（Supabase Edge Function）';
    }
    final host = Uri.tryParse(_ocrApiUrl.trim())?.host ?? '';
    return host.isNotEmpty
        ? '自备模型接口（$host）'
        : '自备模型接口（尚未配置地址）';
  }

  AiGatewayConfig buildAiGatewayConfig({String? userAccessToken}) {
    return AiGatewayConfig(
      routeMode: _aiRouteMode,
      apiUrl: _ocrApiUrl,
      apiKey: _ocrApiKey,
      modelName: _ocrModelName,
      supabaseUrl: _supabaseUrl,
      supabaseAnonKey: _supabaseAnonKey,
      userAccessToken: userAccessToken,
    );
  }

  Future<SharedPreferences?> _ensurePrefs() async {
    if (_prefs != null) return _prefs;
    try {
      _prefs = await SharedPreferences.getInstance();
    } catch (e) {
      debugPrint('SettingsProvider._ensurePrefs failed: $e');
    }
    return _prefs;
  }

  Future<void> init() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_disposed) return;
      _prefs = prefs;
      final themeIndex = _prefs!.getInt('themeMode') ?? 0;
      _themeMode =
          ThemeMode.values[themeIndex.clamp(0, ThemeMode.values.length - 1)];
      _showWeekends = _prefs!.getBool('showWeekends') ?? true;
      _showNonCurrentWeekCourses =
          _prefs!.getBool('showNonCurrentWeekCourses') ?? false;
      _ocrApiUrl = _prefs!.getString('ocrApiUrl') ?? defaultAiApiUrl;
      try {
        _ocrApiKey = await _secureStorage.read(_prefs!, 'ocrApiKey');
      } catch (e) {
        debugPrint('SettingsProvider secure key read degraded: $e');
        _ocrApiKey = '';
      }
      if (_disposed) return;
      _ocrModelName = _prefs!.getString('ocrModelName') ?? defaultAiModelName;

      final hasCustomCloudOverride =
          _prefs!.containsKey('supabaseUrl') ||
          _prefs!.containsKey('supabaseAnonKey');
      if (hasCustomCloudOverride) {
        _supabaseUrl = (_prefs!.getString('supabaseUrl') ?? '')
            .trim()
            .replaceAll(RegExp(r'/+$'), '');
        _supabaseAnonKey = (_prefs!.getString('supabaseAnonKey') ?? '').trim();
      } else {
        _supabaseUrl = envSupabaseUrl.trim().replaceAll(RegExp(r'/+$'), '');
        _supabaseAnonKey = envSupabaseAnonKey.trim();
      }

      final savedMode = _prefs!.getString('aiRouteMode');
      if (savedMode == AiRouteMode.serverManaged.name) {
        _aiRouteMode = AiRouteMode.serverManaged;
      } else if (savedMode == AiRouteMode.customApiKey.name) {
        _aiRouteMode = AiRouteMode.customApiKey;
      } else {
        _aiRouteMode = hasCloudServerConfig
            ? AiRouteMode.serverManaged
            : AiRouteMode.customApiKey;
      }

      final seedColorValue = _prefs!.getInt('seedColor');
      if (seedColorValue != null) {
        _seedColor = Color(seedColorValue);
      }
      _aiConsentServerManaged =
          _prefs!.getBool('aiConsentServerManaged') ?? false;
      _aiConsentCustomApiKey =
          _prefs!.getBool('aiConsentCustomApiKey') ?? false;
      _aiShareWorkspaceContext =
          _prefs!.getBool('aiShareWorkspaceContext') ?? true;
      _desktopRemindersEnabled =
          _prefs!.getBool('desktopRemindersEnabled') ?? true;
      _minimizeToTray = _prefs!.getBool('minimizeToTray') ?? false;
      _semesterStartConfirmed =
          _prefs!.getBool('semesterStartConfirmed') ?? false;
      _fontPreset = AppFontPreset.fromId(_prefs!.getString('fontPreset'));
      AppTypography.setActivePreset(_fontPreset);
      NotificationService().setDesktopRemindersEnabled(
        _desktopRemindersEnabled,
      );
      if (DesktopWindowService.isWindowsDesktop) {
        await DesktopWindowService.instance.setMinimizeToTray(_minimizeToTray);
        if (_disposed) return;
      }
    } catch (e) {
      debugPrint('SettingsProvider.init degraded to defaults: $e');
    }
    if (_disposed) return;
    _initialized = true;
    _safeNotify();
  }

  Future<void> setThemeMode(ThemeMode mode) async {
    _themeMode = mode;
    await (await _ensurePrefs())?.setInt('themeMode', mode.index);
    _safeNotify();
  }

  Future<void> setShowWeekends(bool show) async {
    _showWeekends = show;
    await (await _ensurePrefs())?.setBool('showWeekends', show);
    _safeNotify();
  }

  Future<void> setShowNonCurrentWeekCourses(bool show) async {
    if (_showNonCurrentWeekCourses == show) return;
    _showNonCurrentWeekCourses = show;
    await (await _ensurePrefs())?.setBool('showNonCurrentWeekCourses', show);
    _safeNotify();
  }

  Future<void> setSeedColor(Color color) async {
    _seedColor = color;
    await (await _ensurePrefs())?.setInt('seedColor', color.toARGB32());
    _safeNotify();
  }

  Future<void> setAiRouteMode(AiRouteMode mode) async {
    _aiRouteMode = mode;
    await (await _ensurePrefs())?.setString('aiRouteMode', mode.name);
    _safeNotify();
  }

  Future<void> setOcrApiUrl(String url) async {
    _ocrApiUrl = url;
    await (await _ensurePrefs())?.setString('ocrApiUrl', url);
    _safeNotify();
  }

  Future<void> setOcrApiKey(String key) async {
    final prefs = await _ensurePrefs();
    if (prefs != null) {
      await _secureStorage.write(prefs, 'ocrApiKey', key);
    }
    _ocrApiKey = key;
    _safeNotify();
  }

  Future<void> setOcrModelName(String name) async {
    _ocrModelName = name;
    await (await _ensurePrefs())?.setString('ocrModelName', name);
    _safeNotify();
  }

  Future<void> setCloudServerConfig({
    required String url,
    required String anonKey,
  }) async {
    _supabaseUrl = url.trim().replaceAll(RegExp(r'/+$'), '');
    _supabaseAnonKey = anonKey.trim();
    final prefs = await _ensurePrefs();
    await prefs?.setString('supabaseUrl', _supabaseUrl);
    await prefs?.setString('supabaseAnonKey', _supabaseAnonKey);
    _safeNotify();
  }

  /// 恢复打包内置的官方云端服务地址（清除用户手动覆写键，避免误清后无法找回内置凭据）。
  Future<void> resetToBuiltInCloudServerConfig() async {
    if (!hasBuiltInCloudServerConfig) return;
    _supabaseUrl = envSupabaseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    _supabaseAnonKey = envSupabaseAnonKey.trim();
    final prefs = await _ensurePrefs();
    await prefs?.remove('supabaseUrl');
    await prefs?.remove('supabaseAnonKey');
    _safeNotify();
  }

  Future<void> setAiDataConsent(AiRouteMode mode, bool consented) async {
    final prefs = await _ensurePrefs();
    if (mode == AiRouteMode.serverManaged) {
      _aiConsentServerManaged = consented;
      await prefs?.setBool('aiConsentServerManaged', consented);
    } else {
      _aiConsentCustomApiKey = consented;
      await prefs?.setBool('aiConsentCustomApiKey', consented);
    }
    _safeNotify();
  }

  Future<void> setAiShareWorkspaceContext(bool share) async {
    _aiShareWorkspaceContext = share;
    await (await _ensurePrefs())?.setBool('aiShareWorkspaceContext', share);
    _safeNotify();
  }

  Future<void> setDesktopRemindersEnabled(bool enabled) async {
    _desktopRemindersEnabled = enabled;
    await (await _ensurePrefs())?.setBool('desktopRemindersEnabled', enabled);
    NotificationService().setDesktopRemindersEnabled(enabled);
    _safeNotify();
  }

  Future<void> setMinimizeToTray(bool enabled) async {
    _minimizeToTray = enabled;
    await (await _ensurePrefs())?.setBool('minimizeToTray', enabled);
    if (DesktopWindowService.isWindowsDesktop) {
      await DesktopWindowService.instance.setMinimizeToTray(enabled);
    }
    _safeNotify();
  }

  Future<void> markSemesterStartConfirmed([bool confirmed = true]) async {
    if (_semesterStartConfirmed == confirmed) return;
    _semesterStartConfirmed = confirmed;
    await (await _ensurePrefs())?.setBool('semesterStartConfirmed', confirmed);
    _safeNotify();
  }

  Future<void> setFontPreset(AppFontPreset preset) async {
    if (_fontPreset == preset) return;
    _fontPreset = preset;
    AppTypography.setActivePreset(preset);
    await (await _ensurePrefs())?.setString('fontPreset', preset.id);
    _safeNotify();
  }

  Future<void> resetAiDataConsents() async {
    _aiConsentServerManaged = false;
    _aiConsentCustomApiKey = false;
    final prefs = await _ensurePrefs();
    await prefs?.setBool('aiConsentServerManaged', false);
    await prefs?.setBool('aiConsentCustomApiKey', false);
    _safeNotify();
  }
}
