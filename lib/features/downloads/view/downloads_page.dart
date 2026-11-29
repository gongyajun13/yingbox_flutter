import 'package:flutter/material.dart';

import '../../../core/widgets/yb_placeholder_page.dart';

class DownloadsPage extends StatelessWidget {
  const DownloadsPage({super.key});

  @override
  Widget build(BuildContext context) {
    return const YbPlaceholderPage(
      title: '下载',
      description: '下载队列、分片进度、失败重试与入库状态。\nM3 接入原项目的下载服务。',
    );
  }
}
