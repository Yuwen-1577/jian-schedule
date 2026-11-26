import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../providers/settings_provider.dart';
import 'settings_widgets.dart';

class OcrConfigSection extends StatelessWidget {
  const OcrConfigSection({super.key});

  void _editOcrConfig(
    BuildContext context,
    String title,
    String initialValue,
    Function(String) onSave, {
    bool isPassword = false,
  }) {
    final controller = TextEditingController(text: initialValue);
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('修改 $title'),
        content: TextField(
          controller: controller,
          obscureText: isPassword,
          decoration: InputDecoration(hintText: '请输入 $title'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () {
              onSave(controller.text.trim());
              Navigator.pop(ctx);
            },
            child: const Text('保存'),
          ),
        ],
      ),
    );
  }

  void _showApiTutorial(BuildContext context) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('获取 API Key 教程'),
        content: const SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '默认已预设 DeepSeek 接口（支持视觉识图与提纲出题），也兼容阿里云百炼、OpenAI 等任意 OpenAI 协议接口。后续上线账号服务后将支持免配置官方免费额度。',
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
              SizedBox(height: 12),
              Text('1. 访问 platform.deepseek.com（或任意兼容平台）并登录。'),
              SizedBox(height: 4),
              Text('2. 在控制台创建 API Key（通常以 sk- 开头）并复制。'),
              SizedBox(height: 4),
              Text('3. 将其粘贴到下方「API Key」设置项即可使用。'),
              SizedBox(height: 12),
              Text(
                '注：如需使用其他模型服务商，对应修改 API Base URL 和 Model Name 即可。',
                style: TextStyle(color: Colors.grey, fontSize: 12),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('明白了'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final settings = context.watch<SettingsProvider>();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SectionTitle(title: 'AI 模型配置（自带 Key）'),
        Card(
          child: Column(
            children: [
              ListTile(
                leading: const Icon(Icons.help_outline, color: Colors.blue),
                title: const Text(
                  '如何获取免费的 API Key？',
                  style: TextStyle(color: Colors.blue),
                ),
                onTap: () => _showApiTutorial(context),
              ),
              const Divider(height: 1),
              ListTile(
                title: const Text('API Base URL'),
                subtitle: Text(
                  settings.ocrApiUrl.isEmpty ? '未设置' : settings.ocrApiUrl,
                ),
                trailing: const Icon(Icons.edit, size: 18),
                onTap: () => _editOcrConfig(
                  context,
                  'API Base URL',
                  settings.ocrApiUrl,
                  settings.setOcrApiUrl,
                ),
              ),
              const Divider(height: 1),
              ListTile(
                title: const Text('API Key'),
                subtitle: Text(settings.ocrApiKey.isEmpty ? '未设置' : '••••••••'),
                trailing: const Icon(Icons.edit, size: 18),
                onTap: () => _editOcrConfig(
                  context,
                  'API Key',
                  settings.ocrApiKey,
                  settings.setOcrApiKey,
                  isPassword: true,
                ),
              ),
              const Divider(height: 1),
              ListTile(
                title: const Text('Model Name'),
                subtitle: Text(
                  settings.ocrModelName.isEmpty ? '未设置' : settings.ocrModelName,
                ),
                trailing: const Icon(Icons.edit, size: 18),
                onTap: () => _editOcrConfig(
                  context,
                  'Model Name',
                  settings.ocrModelName,
                  settings.setOcrModelName,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 20),
      ],
    );
  }
}
