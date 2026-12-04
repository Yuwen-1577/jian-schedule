import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';

import '../models/course.dart';
import '../utils/constants.dart';
import 'ai_gateway_service.dart';
import 'document_extract_service.dart';
import 'schedule_data_validator.dart';
import 'server_contracts.dart';

class OcrImportService {
  static const int maxImageBytes = 10 * 1024 * 1024;
  static const int maxResponseBytes = 2 * 1024 * 1024;
  static const Duration requestTimeout = Duration(seconds: 60);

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
     - 若未明确标出周次，默认假定为 1-16 周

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

  /// 通过统一 AI 网关（支持官方托管额度 + BYOK）解析课表截图。
  static Future<List<Course>> parseImageWithGateway({
    required String imagePath,
    required AiGateway gateway,
  }) async {
    final imageFile = File(imagePath);
    final imageLength = await imageFile.length();
    if (imageLength == 0) {
      throw const AiGatewayException('所选图片为空文件');
    }
    if (imageLength > maxImageBytes) {
      throw const AiGatewayException('图片过大，最大支持 10 MB');
    }

    final bytes = await imageFile.readAsBytes();
    final inspection = DocumentExtractService.inspectImageBytes(bytes);
    if (inspection == null) {
      throw const AiGatewayException('所选文件不是有效的图片格式（文件头校验失败）');
    }
    if (inspection.width > DocumentExtractService.maxImageDimension ||
        inspection.height > DocumentExtractService.maxImageDimension ||
        inspection.width * inspection.height >
            DocumentExtractService.maxImagePixels) {
      throw AiGatewayException(
        '图片分辨率过大（${inspection.width}×${inspection.height}），请缩放后重试',
      );
    }
    final mimeType = inspection.mimeType;

    final rawContent = await gateway.complete(
      systemPrompt: _systemPrompt,
      userPrompt: '请提取这张课表截图中的所有课程信息。',
      imageBytes: bytes,
      imageMimeType: mimeType,
    );

    final content = UnifiedAiGateway.extractJsonPayload(rawContent);
    dynamic jsonMap;
    try {
      jsonMap = jsonDecode(content);
    } on FormatException {
      throw const AiGatewayException('模型输出的课程内容不是有效 JSON');
    }
    if (jsonMap is! Map) {
      throw const AiGatewayException('模型输出格式异常：课程内容必须是对象');
    }

    try {
      final random = Random.secure();
      return ScheduleDataValidator.parseOcrCourses(
        jsonMap['courses'],
        idFactory: () => const Uuid().v4(),
        colorFactory: () => presetColors[random.nextInt(presetColors.length)],
      );
    } on ScheduleDataValidationException catch (e) {
      throw AiGatewayException('模型输出校验失败：${e.message}');
    }
  }

  /// 兼容旧签名的直连入口（内部已统一收敛到 `UnifiedAiGateway`）。
  static Future<List<Course>> parseImage(
    String imagePath,
    String apiUrl,
    String apiKey,
    String modelName, {
    http.Client? client,
    Duration timeout = requestTimeout,
  }) {
    final gateway = UnifiedAiGateway(
      config: AiGatewayConfig(
        routeMode: AiRouteMode.customApiKey,
        apiUrl: apiUrl,
        apiKey: apiKey,
        modelName: modelName,
      ),
      client: client,
      timeout: timeout,
    );
    return parseImageWithGateway(imagePath: imagePath, gateway: gateway);
  }
}
