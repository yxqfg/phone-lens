import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../../core/api.dart';
import '../../ui/background_art.dart';
import '../../ui/focus.dart';
import '../../ui/theme_tokens.dart';

/// One searchable help entry (title on the left, body on the right).
class _HelpItem {
  final String title;
  final String body;
  const _HelpItem(this.title, this.body);
}

/// A titled group of help entries (the section heading on the page).
class _HelpGroup {
  final String title;
  final List<_HelpItem> items;
  const _HelpGroup(this.title, this.items);
}

/// About & Help page: lens-mate info, a short onboarding flow, and connection
/// troubleshooting. Content is scrollable; the illustration sits at the very
/// bottom-right, dimmed, so it never fights the text.
///
/// The help copy is data-driven ([_groups]) so it can be searched and jumped
/// to per section instead of being a long hardcoded wall of text.
class AboutScreen extends StatefulWidget {
  /// Optional store injection: the settings hub already owns the app's
  /// LensStore. Kept for call-site compatibility.
  final LensStore? store;

  const AboutScreen({super.key, this.store});

  @override
  State<AboutScreen> createState() => _AboutScreenState();
}

class _AboutScreenState extends State<AboutScreen> {
  /// All help content, verbatim. Rendering, searching and the section chips
  /// all read from this single list.
  static const List<_HelpGroup> _groups = <_HelpGroup>[
    _HelpGroup('快速上手', <_HelpItem>[
      _HelpItem('1. 电脑端', '启动 dsh 后,右下角出现 📷 悬浮窗;点击展开。'),
      _HelpItem('2. 配对', '手机 App 扫描悬浮窗里的二维码(或手动输入 主机:端口:配对码);设备名会自动用手机型号。'),
      _HelpItem(
        '3. 拍照',
        '电脑端点「拍照并注入」,或手机 App 按快门;照片按「收到图片后」的勾选注入电脑端输入框和/或存入文件夹。',
      ),
      _HelpItem('4. 发送', '在 dsh 输入框补充文字,点发送,图片即随消息进入会话。'),
    ]),
    _HelpGroup('常用设置', <_HelpItem>[
      _HelpItem(
        '收到图片后',
        '电脑端悬浮窗的「收到图片后…」按钮或手机取景页右上角的文件夹图标,均可进入设置:「注入本对话」把照片放入电脑端输入框,待确认后发送;「存至文件夹」保存到电脑上的指定文件夹。两项可同时勾选;两端双向同步,手机可遥控修改。',
      ),
      _HelpItem(
        '默认目录',
        '仅勾选「存至文件夹」时才显示目录选择,默认目录是电脑端 dsh 的工作目录;两项都不选就退出,会自动恢复为勾选「注入本对话」。',
      ),
      _HelpItem(
        '多设备',
        '多个手机可同时配对;电脑端已连接时点「＋ 新增设备」可再配一台,新手机连上后自动切为主机;电脑端小窗可选看某台,双击设备名可重命名;未选中的手机会暂停预览但仍可上传。',
      ),
      _HelpItem('设为主机', '取景页点「设为主机」自动开启本机预览,并把电脑端预览切换到本机,其他设备随即暂停。'),
      _HelpItem(
        '上传队列',
        '断网或电脑端未启动时,拍摄与相册发送的照片自动进入上传队列(取景页右上角角标);连接恢复后自动续传,失败可重试。',
      ),
      _HelpItem(
        '上传画质',
        '设置 → 拍摄与上传 → 上传画质:点开条目从底部弹窗选档,共五档:原图 / 高(2048px) / 中(1280px,默认) / 低(960px) / 极低(320px)。',
      ),
      _HelpItem(
        '推流画质',
        '设置 → 拍摄与上传 → 推流画质:点开条目从底部弹窗选档,共四档:极低(320P 8fps) / 低(480P 10fps) / 中(640P 10fps,默认) / 高(720P 10fps);仅影响电脑端实时取景,不影响照片画质,切换立即生效。',
      ),
      _HelpItem(
        '取景页右上角',
        '右上角按钮叠加在预览上,依次是:上传队列角标(有排队时)、闪光灯、前后镜头切换、设置(文件夹图标)、变焦倍率胶囊;均为圆形小按钮。',
      ),
      _HelpItem('镜头切换', '取景页右上角按钮可切换前后镜头(单摄设备自动隐藏);电脑端对话内模型同样能通过工具切换镜头。'),
      _HelpItem('空闲自动关闭相机', '长时间无拍摄自动关闭摄像头降温省电(默认 5 分钟);点拍摄键或「启动预览」立即恢复。'),
      _HelpItem(
        '对焦',
        '设置 → 拍摄与上传 → 「取景对焦」:开启后点击对焦、长按锁定对焦;锁定后左上角常驻「对焦锁定」角标,再点击对焦即解锁。',
      ),
      _HelpItem('缩放', '取景画面双指捏合即可变焦(多摄手机自动走光学变焦);放大后右上角显示当前倍率,回到 1.0x 自动隐藏。'),
      _HelpItem(
        '闪光灯',
        '取景页右上角闪光灯按钮:关 → 自动(光线昏暗时拍照自动闪光)→ 常亮 三态循环;常亮会随空闲关相机一起熄灭,唤醒后自动恢复。',
      ),
      _HelpItem(
        '裁剪',
        '设置 → 拍摄与上传 → 默认裁剪范围(默认 100%,整图):进入裁剪页可拖四角调整范围;裁剪页点 ✕ 丢弃、点「完成」输出;裁剪开启后取景页底部按钮显示「编辑开启」并呈橙色。',
      ),
      _HelpItem(
        '画笔/马赛克',
        '裁剪页底部「裁剪/画笔/马赛克」三种模式:画笔直接涂抹,马赛克块状打码,各有三档粗细/模糊度,可逐笔撤销;旋转 90° 会清空笔迹。',
      ),
      _HelpItem('批量上传', '相册多选直接批量发送;开启裁剪后逐张裁切并自动上传,中途点 ✕ 丢弃剩余全部。'),
      _HelpItem('拍照提醒', '设置 → 拍摄与上传:电脑端(含对话内模型)请求本机拍照时,弹出消息条并震动两次提醒;默认开启,可关闭。'),
      _HelpItem(
        '唤醒后对焦等待',
        '设置 → 拍摄与上传:摄像头从休眠被远程请求唤醒后,先等待对焦收敛再拍(默认 1.5 秒,可选直接拍/0.8/3 秒),避免糊片。',
      ),
      _HelpItem(
        '模型控制相机',
        '在电脑端 dsh 设置 → PhoneLens 可管理「模型相机工具」:允许对话内模型拍照、关闭/恢复手机摄像头;照片直接进入模型视野,不进输入框、不落文件夹;默认每次调用需在电脑端确认。',
      ),
      _HelpItem('版本一致性', '设置 → 连接与配对 显示电脑端插件版本;两端版本不一致会黄色提醒,建议两端一起更新。'),
      _HelpItem(
        '发送历史',
        '设置 → 拍摄与上传 → 发送历史:保留方式(仅记录/图片留档/不留痕迹)与定期自动清除可配;不影响配对记忆。',
      ),
      _HelpItem('自动切换', '设置 → 连接与配对 → 「自动选择可用连接」:当前电脑不可达时自动切到可用的已配对电脑(默认关)。'),
      _HelpItem('检查更新', '设置 → 检查更新;APP 启动时也会自动检查,有新版时在设置页提示;电脑端插件在悬浮窗内有更新提醒。'),
    ]),
    // 工作:手机直接参与电脑端会话。1.2.0 起默认开启,是独立一级
    // 页签——帮助页此前只有相机内容,用户反馈「工作部分缺失」,故单列一组。
    _HelpGroup('工作', <_HelpItem>[
      _HelpItem(
        '打开工作页签',
        '设置 → 工作:默认已开启,底部导航会出现「工作」页签(底部四个标签只显示图标、不显示文字);关闭后页签隐藏,重新打开即恢复,无需重启 App。',
      ),
      _HelpItem('会话列表', '工作页按工作区分组列出电脑端会话;点组头展开/收起,右上角搜索可过滤;组头「＋」可在该工作区新建会话。'),
      _HelpItem(
        '手机参与对话',
        '进入会话即可看到电脑端 AI 的实时输出(Markdown/LaTeX 正常渲染);手机可直接发消息、发图(每条最多 10 张)、输入 / 斜杠命令与 @ 引用。',
      ),
      _HelpItem(
        '新建空白会话',
        '「＋」新建后直接进入空白会话,发第一句即同步到电脑端;未发言就退出,手机列表不会残留空会话(电脑端同样不显示)。',
      ),
      _HelpItem(
        '审批与提问',
        '电脑端发出的审批/提问会同步到手机,可直接「允许/拒绝」或作答;超过 5 分钟未处理的卡变为只读,需到电脑端完成。',
      ),
      _HelpItem(
        '权限档位',
        '会话右上角「模型 / 权限」入口可切权限档位(以电脑端实际提供的档位为准);刚创建、还没发过消息的会话不能切,先发一条消息即可。',
      ),
      _HelpItem('模型切换', '切换模型；会话设置首栏可调思考深度，默认档跟随电脑端默认。'),
      _HelpItem(
        '折叠与执行过程',
        'AI 回复可点击折叠/展开。展开后按步骤显示思考链与工具调用（可再折叠）和次级输出（直接展示）；最终答案始终在折叠外。折叠内正在输出的内容会自动跟随，上滑即可自由翻看。',
      ),
      _HelpItem(
        '定位条',
        '对话页贴边定位条可快速跳到某轮提问：三个按钮（上一轮 / 轮次列表 / 下一轮），上下滑动时出现，停手 2 秒后隐藏。设置 → 工作 → 定位条设置可改左右（默认右侧）、关闭，或让压缩前历史不进轮次列表。',
      ),
      _HelpItem(
        '提醒与后台',
        '设置 → 工作 → 提醒与后台。开启「后台活动」后，退到后台仍保持工作页连接（取景页自动停止推流）；关闭则离开 App 即断开。会话完成时在通知栏提醒，只显示工作区与会话名，可自选铃声；默认仅后台提醒。',
      ),
      _HelpItem('工作页文字大小', '设置 → 工作 → 工作页文字大小,四档可选;只影响工作页与工作对话,其他标签页不受影响。'),
      _HelpItem(
        '输入区外观与壁纸',
        '设置 → 工作 → 输入区外观:可开关毛玻璃(关闭后退回普通卡片)并调透明度,数值越低越透。开关和透明度同时管着工作对话页的这些位置:顶部标题栏、输入栏、屏幕右侧的上一轮/轮次/下一轮三个圆钮、回到底部圆钮,以及对话页里弹出的各种卡片(在线设备、会话设置、文件、待发送队列、选择轮次、命令与引用面板)。同页「壁纸」可上传一张图片,App 自动按屏幕比例居中裁切,只在工作对话页生效(取景、设置、历史等页不显示),可调遮罩强度(默认 50%)让文字更清晰,也可随时移除恢复纯色背景。',
      ),
      _HelpItem(
        '分叉 / 归档 / 产物',
        '会话可按消息分叉、归档;归档后从列表消失,记录仍保留在电脑端;会话里的产物文件可下载后用其他应用打开。',
      ),
      _HelpItem(
        '工作下载',
        '历史页「工作下载」按工作区分组,默认全部折叠,点组头展开;顶部搜索框可搜文件名、工作区名、文件夹名,多个关键词用空格分隔。',
      ),
      _HelpItem('缓存与增量加载', '再次进入会话会先用本地缓存秒开,再向电脑端拉增量;提示「正在进行增量更新」属正常。'),
      _HelpItem(
        '工作异常处理',
        '页签不见了先看设置里的开关;一直加载或加载失败多为电脑端 dsh 未运行或网络断开,返回重进或点「重新加载」;卡上写「请在电脑上处理」说明该请求已过期。',
      ),
    ]),
    _HelpGroup('连接与异常处理', <_HelpItem>[
      _HelpItem(
        '配对失败',
        '确认手机与电脑在同一局域网;重新扫码(配对码15分钟有效,过期可点「刷新」);扫码失败后等十几秒或点「重试扫码」。',
      ),
      _HelpItem(
        '预览无画面',
        '检查手机取景页「启动预览」是否打开、电脑端接收服务(默认端口 8791)是否在运行;多设备时点「设为主机」或到电脑端选中本机。',
      ),
      _HelpItem(
        '连不上 / 频繁断开',
        '确认防火墙放行了接收服务端口(默认 8791,仅私有网段);手机与电脑用同一Wi-Fi或USB网络共享;网络切换后回到 App 会自动重连,也可上滑杀掉 App 后重开。',
      ),
      _HelpItem('找不到配对入口', '设置 → 连接与配对 → 扫码新增配对。'),
      _HelpItem('本机提示“预览暂停”', '另一台手机正在使用电脑端预览;本机仍可上传图片,点「设为主机」即切回本机。'),
      _HelpItem('黑屏提示“电脑端已关闭摄像头”', '对话内模型调用了关闭相机工具(或电脑端请求休眠);点拍摄键或「启动预览」立即恢复。'),
      _HelpItem('换网络后连不上', '开启「自动选择可用连接」,或在设置里点选另一台已配对电脑,选择「设为活动连接」。'),
      _HelpItem(
        '安装/更新 APP',
        '电脑端悬浮窗里的 APP 二维码可扫码直接下载最新安装包;或到 Gitee/GitHub 发行版页下载。安装包为 arm64 架构(主流 64 位安卓机均可)。',
      ),
    ]),
  ];

  final TextEditingController _searchController = TextEditingController();

  /// One key per group heading so the quick chips can scroll to it.
  final List<GlobalKey> _groupKeys = <GlobalKey>[];

  String _query = '';

  // read from the built package (pubspec version) so this page never drifts
  // from the real release again — it used to carry a stale hardcoded literal
  String _version = '';

  @override
  void initState() {
    super.initState();
    for (var i = 0; i < _groups.length; i++) {
      _groupKeys.add(GlobalKey(debugLabel: 'about-help-group-$i'));
    }
    PackageInfo.fromPlatform()
        .then((info) {
          if (mounted) setState(() => _version = info.version);
        })
        .catchError((_) {});
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  /// Query split on whitespace, lowercased: every term must hit (AND).
  List<String> _terms() => _query
      .trim()
      .toLowerCase()
      .split(RegExp(r'\s+'))
      .where((term) => term.isNotEmpty)
      .toList(growable: false);

  /// Match against item title + body + owning group title, case-insensitive.
  bool _matches(_HelpItem item, String groupTitle, List<String> terms) {
    final haystack = '${item.title}\n${item.body}\n$groupTitle'.toLowerCase();
    return terms.every(haystack.contains);
  }

  /// Builds spans for [text] with every occurrence of [terms] bolded in
  /// [highlight]. Overlapping hits are merged so ranges never double up.
  List<TextSpan> _highlightSpans(
    String text,
    List<String> terms,
    TextStyle style,
    Color highlight,
  ) {
    if (terms.isEmpty) return <TextSpan>[TextSpan(text: text, style: style)];
    final lower = text.toLowerCase();
    final ranges = <List<int>>[];
    for (final term in terms) {
      var from = 0;
      while (true) {
        final at = lower.indexOf(term, from);
        if (at < 0) break;
        ranges.add(<int>[at, at + term.length]);
        from = at + term.length;
      }
    }
    if (ranges.isEmpty) return <TextSpan>[TextSpan(text: text, style: style)];
    ranges.sort((a, b) => a[0].compareTo(b[0]));
    final merged = <List<int>>[];
    for (final range in ranges) {
      if (merged.isEmpty || range[0] > merged.last[1]) {
        merged.add(<int>[range[0], range[1]]);
      } else if (range[1] > merged.last[1]) {
        merged.last[1] = range[1];
      }
    }
    final spans = <TextSpan>[];
    var cursor = 0;
    for (final range in merged) {
      if (range[0] > cursor) {
        spans.add(
          TextSpan(text: text.substring(cursor, range[0]), style: style),
        );
      }
      spans.add(
        TextSpan(
          text: text.substring(range[0], range[1]),
          style: style.copyWith(fontWeight: FontWeight.w700, color: highlight),
        ),
      );
      cursor = range[1];
    }
    if (cursor < text.length) {
      spans.add(TextSpan(text: text.substring(cursor), style: style));
    }
    return spans;
  }

  void _clearSearch() {
    _searchController.clear();
    setState(() => _query = '');
  }

  Future<void> _jumpToGroup(int index) async {
    dismissKeyboard(); // 点分组 chip 即收键盘,滚动内容不被输入法遮挡
    final target = _groupKeys[index].currentContext;
    if (target == null) return;
    await Scrollable.ensureVisible(
      target,
      duration: const Duration(milliseconds: 300),
      curve: Curves.easeInOut,
    );
  }

  /// One help row: fixed-width title + wrapping body, hits highlighted.
  Widget _itemRow(BuildContext context, _HelpItem item, List<String> terms) {
    final colors = PLColors.of(context);
    final titleStyle = TextStyle(color: colors.textPrimary, fontSize: 13);
    final bodyStyle = TextStyle(
      color: colors.textSecondary,
      fontSize: 13,
      height: 1.4,
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 4, 20, 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 108,
            child: Text.rich(
              TextSpan(
                children: _highlightSpans(
                  item.title,
                  terms,
                  titleStyle,
                  colors.accent,
                ),
              ),
            ),
          ),
          Expanded(
            child: Text.rich(
              TextSpan(
                children: _highlightSpans(
                  item.body,
                  terms,
                  bodyStyle,
                  colors.accent,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = PLColors.of(context);
    final terms = _terms();
    final searching = terms.isNotEmpty;

    final content = <Widget>[
      // Section quick-jump chips: hidden while searching to avoid clutter.
      if (!searching)
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 2),
          child: Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              for (var i = 0; i < _groups.length; i++)
                ActionChip(
                  label: Text(
                    _groups[i].title,
                    style: TextStyle(color: colors.textSecondary, fontSize: 12),
                  ),
                  backgroundColor: colors.containerBg,
                  side: BorderSide(color: colors.divider),
                  visualDensity: VisualDensity.compact,
                  onPressed: () => _jumpToGroup(i),
                ),
            ],
          ),
        ),
      Padding(
        padding: const EdgeInsets.fromLTRB(20, 18, 20, 0),
        child: Text(
          'PhoneLens',
          style: TextStyle(
            color: colors.textPrimary,
            fontSize: 22,
            fontWeight: FontWeight.bold,
          ),
        ),
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(20, 4, 20, 18),
        child: Text(
          '手机拍照 → dsh 会话 · 实时取景',
          style: TextStyle(color: colors.textSecondary, fontSize: 12),
        ),
      ),
    ];

    // Groups stay grouped while filtering: only matching items are kept, the
    // group heading is preserved, and empty groups disappear entirely.
    var anyGroup = false;
    for (var i = 0; i < _groups.length; i++) {
      final group = _groups[i];
      final items = searching
          ? group.items
                .where((item) => _matches(item, group.title, terms))
                .toList(growable: false)
          : group.items;
      if (items.isEmpty) continue;
      anyGroup = true;
      content.add(
        Padding(
          key: _groupKeys[i],
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 6),
          child: Text.rich(
            TextSpan(
              children: _highlightSpans(
                group.title,
                terms,
                TextStyle(
                  color: colors.accent,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
                colors.accent,
              ),
            ),
          ),
        ),
      );
      for (final item in items) {
        content.add(_itemRow(context, item, terms));
      }
    }

    if (searching && !anyGroup) {
      content.add(
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 28, 20, 8),
          child: Center(
            child: Column(
              children: [
                Icon(Icons.search_off, color: colors.textTertiary, size: 32),
                const SizedBox(height: 10),
                Text(
                  '未找到相关内容',
                  style: TextStyle(
                    color: colors.textPrimary,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '换个关键词试试',
                  style: TextStyle(color: colors.textTertiary, fontSize: 12),
                ),
              ],
            ),
          ),
        ),
      );
    }

    // Contact block, version and art always render (never filtered/searched).
    content.addAll(<Widget>[
      const SizedBox(height: 8),
      Padding(
        padding: const EdgeInsets.fromLTRB(20, 6, 20, 6),
        child: Text(
          '联系',
          style: TextStyle(color: colors.textTertiary, fontSize: 14),
        ),
      ),
      const _Contact('Bilibili', '云下千风过'),
      const _Contact('GitHub', 'github.com/yxqfg/phone-lens'),
      const _Contact('插件市场', 'awesome-dsh-plugin/awesome-dsh-plugin'),
      Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
        child: Text(
          _version.isEmpty ? 'PhoneLens 直连取景' : 'v$_version · PhoneLens 直连取景',
          style: TextStyle(color: colors.textTertiary, fontSize: 12),
        ),
      ),
      // illustration pinned at the very bottom-right of the scroll
      const Padding(
        padding: EdgeInsets.only(top: 12, bottom: 0),
        child: BackgroundArt(positioned: false, widthFactor: 0.5),
      ),
      const SizedBox(height: 8),
    ]);

    return Scaffold(
      backgroundColor: colors.scaffoldBg,
      appBar: AppBar(
        title: const Text('关于和帮助'),
        backgroundColor: colors.scaffoldBg,
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 4),
            child: TextField(
              controller: _searchController,
              onChanged: (value) => setState(() => _query = value),
              textInputAction: TextInputAction.search,
              // 搜索完点页面其它地方/按搜索键立即收键盘:避免焦点仍挂在
              // 搜索框上,后续点按钮或关闭弹窗时输入法又弹出来。
              onTapOutside: unfocusOnTapOutside,
              onSubmitted: (_) => dismissKeyboard(),
              style: TextStyle(color: colors.textPrimary, fontSize: 14),
              decoration: InputDecoration(
                hintText: '搜索帮助内容',
                hintStyle: TextStyle(color: colors.textTertiary, fontSize: 14),
                prefixIcon: Icon(
                  Icons.search,
                  color: colors.textTertiary,
                  size: 20,
                ),
                suffixIcon: _searchController.text.isEmpty
                    ? null
                    : IconButton(
                        icon: Icon(
                          Icons.clear,
                          color: colors.textTertiary,
                          size: 18,
                        ),
                        tooltip: '清空搜索',
                        onPressed: _clearSearch,
                      ),
                isDense: true,
                filled: true,
                fillColor: colors.containerBg,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 12,
                ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide(color: colors.divider),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide(color: colors.divider),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide(color: colors.accent),
                ),
              ),
            ),
          ),
          Expanded(
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: content,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _Contact extends StatelessWidget {
  final String label;
  final String value;
  const _Contact(this.label, this.value);
  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 3, 20, 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 108,
            child: Text(
              label,
              style: TextStyle(
                color: PLColors.of(context).textTertiary,
                fontSize: 14,
              ),
            ),
          ),
          Expanded(
            child: GestureDetector(
              // tap-to-copy: no url_launcher dependency, still makes the
              // handles usable instead of dead text
              onTap: () {
                Clipboard.setData(ClipboardData(text: value));
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text('已复制'),
                    duration: Duration(milliseconds: 1200),
                  ),
                );
              },
              child: Text(
                value,
                style: TextStyle(
                  color: PLColors.of(context).textPrimary,
                  fontSize: 14,
                  height: 1.4,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
