import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as path;
import 'package:uuid/uuid.dart';

import '../models/course.dart';
import '../utils/constants.dart';
import 'schedule_data_validator.dart';

class OcrImportService {
  static const int maxImageBytes = 10 * 1024 * 1024;
  static const int maxResponseBytes = 2 * 1024 * 1024;
  static const Duration requestTimeout = Duration(seconds: 45);

  static const String _systemPrompt = '''
你是一个专业的课表结构识别引擎。用户会上传一张课程表截图，你需要精确解析表格中的课程信息，并输出严格的 JSON 格式。

表结构理解规则：
1. 课程表通常为二维网格，列代表星期几（1-7，周一到周日），行代表节次。
2. 每个单元格如果包含课程，提取以下信息：
   - name: 课程名称（必需，如"高等数学"）
   - teacher: 授课教师（如"张三"，无则为空字符串）
   - room: 上课地点/教室（如"教学楼A101"，无则为空字符串）
   - day: 星期几（1代表周一，7代表周日，整数）
   - startPeriod: 开始节次（如第一节开始则为1，整数）
   - duration: 持续节次（如占用1、2节，则duration为2，整数）
   - activeWeeks: 上课的周次列表（整数数组）。
     - 若写明"1-8周"，则解析为 [1,2,3,4,5,6,7,8]
     - 若写明"1-8周单周"，则解析为 [1,3,5,7]
     - 若未明确标出周次，默认假定为 1-25 周

输出要求：
必须只输出以下格式的纯净 JSON，不要包含任何 markdown 代码块（如 ```json 等），直接返回 `{` 开头的数据。
{
  "courses": [
    {
      "name": "课程名称",
      "teacher": "教师",
      "room": "教室",
      "day": 1,
      "startPeriod": 1,
      "duration": 2,
      "activeWeeks": [1, 2, 3, 4]
    }
  ]
}
''';

  static Future<List<Course>> parseImage(
    String imagePath,
    String apiUrl,
    String apiKey,
    String modelName,
    {http.Client? client, Duration timeout = requestTimeout}
  ) async {
    if (apiUrl.isEmpty || apiKey.isEmpty || modelName.isEmpty) {
      throw Exception('请先在设置中配置完整的 OCR 大模型 API 信息');
    }
    if (apiUrl.length > 2048 || apiKey.length > 8192 || modelName.length > 200) {
      throw Exception('OCR API 配置内容过长，请检查设置');
    }

    final uri = _validateApiUri(apiUrl);
    final imageFile = File(imagePath);
    final imageLength = await imageFile.length();
    if (imageLength == 0) {
      throw Exception('所选图片为空文件');
    }
    if (imageLength > maxImageBytes) {
      throw Exception('图片过大，最大支持 10 MB');
    }

    final bytes = await imageFile.readAsBytes();
    final base64Image = base64Encode(bytes);
    final mimeType = _mimeTypeForPath(imagePath);

    final requestBody = {
      "model": modelName,
      "messages": [
        {"role": "system", "content": _systemPrompt},
        {
          "role": "user",
          "content": [
            {"type": "text", "text": "请提取这张课表截图中的所有课程信息。"},
            {
              "type": "image_url",
              "image_url": {"url": "data:$mimeType;base64,$base64Image"},
            },
          ],
        },
      ],
      "temperature": 0.1,
    };

    final ownsClient = client == null;
    final httpClient = client ?? http.Client();
    late http.Response response;
    try {
      response = await httpClient
          .post(
            uri,
            headers: {
              'Content-Type': 'application/json; charset=utf-8',
              'Authorization': 'Bearer $apiKey',
            },
            body: jsonEncode(requestBody),
          )
          .timeout(timeout);
    } on TimeoutException {
      throw Exception('模型请求超时，请检查网络后重试');
    } on http.ClientException {
      throw Exception('无法连接 OCR 模型服务，请检查 API 地址和网络');
    } finally {
      if (ownsClient) httpClient.close();
    }

    if (response.statusCode != 200) {
      throw Exception('模型请求失败（HTTP ${response.statusCode}）');
    }
    if (response.bodyBytes.length > maxResponseBytes) {
      throw Exception('模型返回内容过大，已停止解析');
    }

    dynamic responseData;
    try {
      responseData = jsonDecode(utf8.decode(response.bodyBytes));
    } on FormatException {
      throw Exception('模型返回的响应不是有效 JSON');
    }
    if (responseData is! Map) {
      throw Exception('模型返回数据格式异常：响应必须是对象');
    }
    final choices = responseData['choices'] as List?;
    if (choices == null || choices.isEmpty) {
      throw Exception('模型返回数据格式异常：缺少 choices');
    }
    final firstChoice = choices.first;
    if (firstChoice is! Map || firstChoice['message'] is! Map) {
      throw Exception('模型返回数据格式异常：缺少 message');
    }
    final rawContent = (firstChoice['message'] as Map)['content'];
    if (rawContent is! String || rawContent.trim().isEmpty) {
      throw Exception('模型返回数据格式异常：content 必须是非空字符串');
    }

    var content = rawContent.trim();
    if (content.startsWith('```')) {
      final match = RegExp(r'```(?:json)?\s*([\s\S]*?)```').firstMatch(content);
      if (match != null) {
        content = match.group(1)!.trim();
      }
    }

    dynamic jsonMap;
    try {
      jsonMap = jsonDecode(content);
    } on FormatException {
      throw Exception('模型输出的课程内容不是有效 JSON');
    }
    if (jsonMap is! Map) {
      throw Exception('模型输出格式异常：课程内容必须是对象');
    }

    try {
      final random = Random.secure();
      return ScheduleDataValidator.parseOcrCourses(
        jsonMap['courses'],
        idFactory: () => const Uuid().v4(),
        colorFactory: () => presetColors[random.nextInt(presetColors.length)],
      );
    } on ScheduleDataValidationException catch (e) {
      throw Exception('模型输出校验失败：${e.message}');
    }
  }

  static Uri _validateApiUri(String apiUrl) {
    final Uri uri;
    try {
      uri = Uri.parse(apiUrl);
    } on FormatException {
      throw Exception('OCR API 地址格式无效');
    }
    final host = uri.host.toLowerCase();
    final isLoopback = host == 'localhost' ||
        host == '::1' ||
        host.startsWith('127.');
    final usesSecureTransport = uri.scheme.toLowerCase() == 'https';
    final usesLocalHttp = uri.scheme.toLowerCase() == 'http' && isLoopback;
    if (host.isEmpty || (!usesSecureTransport && !usesLocalHttp)) {
      throw Exception('OCR API 必须使用 HTTPS；本机 localhost 调试可使用 HTTP');
    }
    if (uri.userInfo.isNotEmpty) {
      throw Exception('OCR API 地址中不能包含用户名或密码');
    }
    return uri;
  }

  static String _mimeTypeForPath(String imagePath) {
    return switch (path.extension(imagePath).toLowerCase()) {
      '.png' => 'image/png',
      '.webp' => 'image/webp',
      '.gif' => 'image/gif',
      '.bmp' => 'image/bmp',
      _ => 'image/jpeg',
    };
  }
}
