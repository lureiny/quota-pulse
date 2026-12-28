import 'dart:convert';

import 'package:flutter/material.dart' show ThemeMode;
import 'package:shared_preferences/shared_preferences.dart';

enum ProviderType { sub2api, cliproxy }

extension ProviderTypeX on ProviderType {
  String get key => name;

  String get label => switch (this) {
        ProviderType.sub2api => 'sub2api',
        ProviderType.cliproxy => 'CLIProxyAPI',
      };

  String get keyLabel => switch (this) {
        ProviderType.sub2api => 'Admin API Key (x-api-key)',
        ProviderType.cliproxy => 'Management Key',
      };

  bool get hasUsageLog => this == ProviderType.sub2api;

  String get baseUrlHint => switch (this) {
        ProviderType.sub2api => 'https://your-sub2api-host',
        ProviderType.cliproxy => 'http://127.0.0.1:8317',
      };
}

/// 一个 Provider 实例(一个后台 + 一份鉴权)。
class ProviderInstance {
  final String id; // 稳定 id(钉住托盘 / 列表 key 用)
  final ProviderType type;
  final String name;
  final String baseUrl;
  final String apiKey;
  // 可选出站代理:http(s):// / socks5://(可带 user:pass@,socks5h 也接受)。
  // 空 = 直连;设置后该实例所有 API 请求经代理发出(由 Go 核心执行)。
  final String proxy;
  final bool enabled; // 是否参与轮询;false=临时禁用(保留配置、从核心配置/主面板排除)

  const ProviderInstance({
    required this.id,
    this.type = ProviderType.sub2api,
    this.name = '',
    this.baseUrl = '',
    this.apiKey = '',
    this.proxy = '',
    this.enabled = true,
  });

  bool get configured => baseUrl.trim().isNotEmpty && apiKey.trim().isNotEmpty;

  Map<String, dynamic> toJson() => {
        'id': id,
        'type': type.key,
        'name': name,
        'base_url': baseUrl,
        'api_key': apiKey,
        'proxy': proxy,
        'enabled': enabled,
      };

  factory ProviderInstance.fromJson(Map<String, dynamic> j) => ProviderInstance(
        id: j['id'] as String? ?? '',
        type: ProviderType.values.firstWhere(
          (t) => t.key == j['type'],
          orElse: () => ProviderType.sub2api,
        ),
        name: j['name'] as String? ?? '',
        baseUrl: j['base_url'] as String? ?? '',
        apiKey: j['api_key'] as String? ?? '',
        // 老配置无此键 → 直连(无回归)。
        proxy: j['proxy'] as String? ?? '',
        // 老配置无此键 → 默认启用(无回归)。
        enabled: j['enabled'] as bool? ?? true,
      );
}

/// 多实例列表布局。
enum ListLayout { grouped, tabs }

/// 主题模式(可设置;默认跟随系统)。
enum ThemeChoice { system, light, dark }

extension ThemeChoiceX on ThemeChoice {
  ThemeMode toThemeMode() => switch (this) {
        ThemeChoice.system => ThemeMode.system,
        ThemeChoice.light => ThemeMode.light,
        ThemeChoice.dark => ThemeMode.dark,
      };
}

/// 托盘显示内容模式。
enum TrayMode { allAccounts, pinnedAccounts }

/// 托盘显示量:使用量(利用率)或剩余量(1-利用率)。默认使用量。
enum TrayMetric { usage, remaining }

/// 重置时间显示:倒计时(剩余时间)或绝对时刻。主页与托盘/菜单栏同时生效。
enum ResetMode { countdown, absolute }

/// 主面板小时用量图表的时间跨度(回看多少小时)。
enum ChartRange { h6, h12, h24, d3, d7, d30 }

extension ChartRangeX on ChartRange {
  int get hours => switch (this) {
        ChartRange.h6 => 6,
        ChartRange.h12 => 12,
        ChartRange.h24 => 24,
        ChartRange.d3 => 72,
        ChartRange.d7 => 168,
        ChartRange.d30 => 720,
      };
  String get label => switch (this) {
        ChartRange.h6 => '6 小时',
        ChartRange.h12 => '12 小时',
        ChartRange.h24 => '24 小时',
        ChartRange.d3 => '3 天',
        ChartRange.d7 => '7 天',
        ChartRange.d30 => '30 天',
      };
  /// 紧凑标签(主面板控件条空间有限,用 6h/3d/30d 这种短写)。
  String get shortLabel => switch (this) {
        ChartRange.h6 => '6h',
        ChartRange.h12 => '12h',
        ChartRange.h24 => '24h',
        ChartRange.d3 => '3d',
        ChartRange.d7 => '7d',
        ChartRange.d30 => '30d',
      };
}

/// core 实际拉取的 trend 窗口固定为最大跨度(7d):UI 再按 chartRange 裁剪显示。
/// 这样改 chartRange 不改 toConfigJson → 不重启核心、不刷新全部用量(见 #4)。
const int kChartFetchHours = 168;

/// 图表样式:堆叠柱状图 / 多系列曲线图。(热力图是独立一块、总显示,不是样式之一。)
enum ChartType { bar, line }

extension ChartTypeX on ChartType {
  String get label => switch (this) {
        ChartType.bar => '柱状图',
        ChartType.line => '曲线图',
      };
}

/// 图表度量:按 token 量 / 按花费($) / 按请求次数。三者正交,切换只改客户端取哪个字段
/// 作图(度量不跨 FFI);请求次数与 token/花费一样可按任意维度聚合(core 侧 COUNT(*))。
enum ChartMetric { tokens, cost, count }

extension ChartMetricX on ChartMetric {
  String get label => switch (this) {
        ChartMetric.tokens => 'Token',
        ChartMetric.cost => '花费',
        ChartMetric.count => '请求次数',
      };
}

/// 图表分组维度(按哪种归类聚合 / 着色)。
enum ChartGroupBy { account, apiKey, model, user, group }

extension ChartGroupByX on ChartGroupBy {
  /// 传给 core 的维度名(与 core/usage 的白名单一致)。
  String get dimension => switch (this) {
        ChartGroupBy.account => 'account',
        ChartGroupBy.apiKey => 'api_key',
        ChartGroupBy.model => 'model',
        ChartGroupBy.user => 'user',
        ChartGroupBy.group => 'group',
      };
  String get label => switch (this) {
        ChartGroupBy.account => '账户',
        ChartGroupBy.apiKey => 'API Key',
        ChartGroupBy.model => '模型',
        ChartGroupBy.user => '用户',
        ChartGroupBy.group => '分组',
      };
}

/// 可作为通知触发源的滚动窗口(id → 展示名);当前支持 Claude 5h / 7d。
/// id 与 core mapper 一致(five_hour / seven_day)。
const Map<String, String> kAlertWindows = {
  'five_hour': '5h',
  'seven_day': '7d',
};

/// 超阈值通知默认监听的窗口(5h + 7d 都开)。
const Set<String> _kDefaultOverWindows = {'five_hour', 'seven_day'};

/// 托盘/悬浮窗/菜单栏默认显示的窗口(5h + 7d 都显示;多行模式即 base/5h/7d 三行)。
const Set<String> _kDefaultDisplayWindows = {'five_hour', 'seven_day'};

/// 解析窗口集合;缺省(键不存在)用 fallback,空列表表示"全关"。
Set<String> _parseWindowSet(Object? raw, Set<String> fallback) {
  if (raw is List) {
    return raw.map((e) => e.toString()).where(kAlertWindows.containsKey).toSet();
  }
  return {...fallback};
}

/// 托盘内容设置(跨平台;Windows=tooltip,macOS=菜单栏标题)。
class TraySettings {
  final TrayMode mode;
  final List<String> pinnedKeys; // 指定账户(可多选)的 key 列表 "instance|accountId"
  final int tickerMs; // 滚动步进间隔(ms;越小越顺也越快)。macOS 菜单栏 + Windows 跑马灯共用
  final int tickerWidth; // 滚动可见宽(字符数)。macOS 菜单栏 + Windows 跑马灯共用
  final TrayMetric metric; // 显示使用量 / 剩余量(默认使用量)
  final Set<String> displayWindows; // 显示哪些滚动窗口(5h/7d,可多选;跨平台生效)
  // Windows 桌面悬浮跑马灯(macOS 无此项;原生浮窗,见 apps/windows/runner_patches/win_ticker)
  final bool windowsTickerEnabled; // 是否启用(默认开)
  final bool windowsTickerMultiline; // 显示模式:false=单行滚动(默认),true=多行铺开
  final bool windowsTickerHideFullscreen; // 前台全屏时自动隐藏(默认关=始终显示)
  final int? windowsTickerX; // 浮窗位置(物理像素;null=原生用默认右下角)
  final int? windowsTickerY;
  // Windows 滚动浮窗可见宽(逻辑像素;可拖拽浮窗边缘或设置滑块调到整屏宽)。
  // null=沿用 tickerWidth*9 兜底,保证老用户无回归;一经拖拽/拉滑块即写入具体像素值。
  final int? windowsTickerWidth;
  // Windows 浮窗「空闲透明度」百分比(鼠标不在窗口上时):0=关闭(常亮不透明),越大越透。
  // 默认 40(≈60% 不透明)。滚动/多行均生效。
  final int windowsTickerIdleTransparency;

  const TraySettings({
    this.mode = TrayMode.allAccounts, // 默认:全部账户
    this.pinnedKeys = const [],
    this.tickerMs = 300, // 默认最慢/最稳(滑块下限即此值)
    this.tickerWidth = 10, // 默认窗口宽 10 字
    this.metric = TrayMetric.usage, // 默认显示使用量
    this.displayWindows = _kDefaultDisplayWindows, // 默认 5h + 7d 都显示
    this.windowsTickerEnabled = true, // 默认开启
    this.windowsTickerMultiline = false, // 默认单行滚动
    this.windowsTickerHideFullscreen = false,
    this.windowsTickerX,
    this.windowsTickerY,
    this.windowsTickerWidth,
    this.windowsTickerIdleTransparency = 40,
  });

  TraySettings copyWith({
    TrayMode? mode,
    List<String>? pinnedKeys,
    int? tickerMs,
    int? tickerWidth,
    TrayMetric? metric,
    Set<String>? displayWindows,
    bool? windowsTickerEnabled,
    bool? windowsTickerMultiline,
    bool? windowsTickerHideFullscreen,
    int? windowsTickerX,
    int? windowsTickerY,
    int? windowsTickerWidth,
    int? windowsTickerIdleTransparency,
  }) =>
      TraySettings(
        mode: mode ?? this.mode,
        pinnedKeys: pinnedKeys ?? this.pinnedKeys,
        tickerMs: tickerMs ?? this.tickerMs,
        tickerWidth: tickerWidth ?? this.tickerWidth,
        metric: metric ?? this.metric,
        displayWindows: displayWindows ?? this.displayWindows,
        windowsTickerEnabled: windowsTickerEnabled ?? this.windowsTickerEnabled,
        windowsTickerMultiline:
            windowsTickerMultiline ?? this.windowsTickerMultiline,
        windowsTickerHideFullscreen:
            windowsTickerHideFullscreen ?? this.windowsTickerHideFullscreen,
        windowsTickerX: windowsTickerX ?? this.windowsTickerX,
        windowsTickerY: windowsTickerY ?? this.windowsTickerY,
        windowsTickerWidth: windowsTickerWidth ?? this.windowsTickerWidth,
        windowsTickerIdleTransparency:
            windowsTickerIdleTransparency ?? this.windowsTickerIdleTransparency,
      );

  /// 清掉浮窗位置(「重置位置」用;copyWith 无法把字段置回 null)。
  TraySettings clearWindowsTickerPos() => TraySettings(
        mode: mode,
        pinnedKeys: pinnedKeys,
        tickerMs: tickerMs,
        tickerWidth: tickerWidth,
        metric: metric,
        displayWindows: displayWindows,
        windowsTickerEnabled: windowsTickerEnabled,
        windowsTickerMultiline: windowsTickerMultiline,
        windowsTickerHideFullscreen: windowsTickerHideFullscreen,
        windowsTickerX: null,
        windowsTickerY: null,
        windowsTickerWidth: windowsTickerWidth, // 重置位置不动宽度
        windowsTickerIdleTransparency: windowsTickerIdleTransparency,
      );

  Map<String, dynamic> toJson() => {
        'mode': mode.name,
        'pinned_keys': pinnedKeys,
        'ticker_ms': tickerMs,
        'ticker_width': tickerWidth,
        'metric': metric.name,
        'display_windows': displayWindows.toList(),
        'win_ticker_enabled': windowsTickerEnabled,
        'win_ticker_multiline': windowsTickerMultiline,
        'win_ticker_hide_fullscreen': windowsTickerHideFullscreen,
        if (windowsTickerX != null) 'win_ticker_x': windowsTickerX,
        if (windowsTickerY != null) 'win_ticker_y': windowsTickerY,
        if (windowsTickerWidth != null) 'win_ticker_width': windowsTickerWidth,
        'win_ticker_idle_transparency': windowsTickerIdleTransparency,
      };

  factory TraySettings.fromJson(Map<String, dynamic> j) => TraySettings(
        mode: _parseTrayMode(j['mode']),
        pinnedKeys: _parsePinnedKeys(j),
        tickerMs: (j['ticker_ms'] as num?)?.toInt() ?? 300,
        tickerWidth: (j['ticker_width'] as num?)?.toInt() ?? 10,
        metric: TrayMetric.values.firstWhere(
          (m) => m.name == j['metric'],
          orElse: () => TrayMetric.usage,
        ),
        displayWindows:
            _parseWindowSet(j['display_windows'], _kDefaultDisplayWindows),
        windowsTickerEnabled: j['win_ticker_enabled'] as bool? ?? true,
        windowsTickerMultiline: j['win_ticker_multiline'] as bool? ?? false,
        windowsTickerHideFullscreen:
            j['win_ticker_hide_fullscreen'] as bool? ?? false,
        windowsTickerX: (j['win_ticker_x'] as num?)?.toInt(),
        windowsTickerY: (j['win_ticker_y'] as num?)?.toInt(),
        windowsTickerWidth: (j['win_ticker_width'] as num?)?.toInt(),
        windowsTickerIdleTransparency:
            (j['win_ticker_idle_transparency'] as num?)?.toInt() ?? 40,
      );
}

/// 迁移:老的 pinnedAccount → pinnedAccounts;已移除的 custom/未知 → allAccounts。
TrayMode _parseTrayMode(Object? raw) {
  switch (raw) {
    case 'pinnedAccount':
    case 'pinnedAccounts':
      return TrayMode.pinnedAccounts;
    default:
      return TrayMode.allAccounts;
  }
}

/// 迁移:新 pinned_keys(列表)优先;否则取老的单个 pinned_key。
List<String> _parsePinnedKeys(Map<String, dynamic> j) {
  final list = j['pinned_keys'];
  if (list is List) {
    return list.map((e) => e.toString()).where((s) => s.isNotEmpty).toList();
  }
  final single = j['pinned_key'];
  if (single is String && single.isNotEmpty) return [single];
  return const [];
}

/// copyWith 的「不改」哨兵:区分调用方省略参数(保持原值)与显式传 null(置空)。
const Object _kNoChange = Object();

/// ChartView 打包主面板图表的全部视图控件(维度/样式/跨度/度量 + 热力图的年份/值),
/// 一次性透传替代脆弱的多参位置回调。全为纯 UI(不进 toConfigJson、不重启核心)。
class ChartView {
  final ChartGroupBy groupBy;
  final ChartType type;
  final ChartRange range;
  final ChartMetric metric;
  final int? heatmapYear; // null=最近 6 个月
  final String? heatmapValue; // null/''=全部(聚合)

  const ChartView({
    required this.groupBy,
    required this.type,
    required this.range,
    required this.metric,
    this.heatmapYear,
    this.heatmapValue,
  });

  ChartView copyWith({
    ChartGroupBy? groupBy,
    ChartType? type,
    ChartRange? range,
    ChartMetric? metric,
    Object? heatmapYear = _kNoChange,
    Object? heatmapValue = _kNoChange,
  }) =>
      ChartView(
        groupBy: groupBy ?? this.groupBy,
        type: type ?? this.type,
        range: range ?? this.range,
        metric: metric ?? this.metric,
        heatmapYear:
            heatmapYear == _kNoChange ? this.heatmapYear : heatmapYear as int?,
        heatmapValue: heatmapValue == _kNoChange
            ? this.heatmapValue
            : heatmapValue as String?,
      );
}

/// 顶层设置:多实例 + 布局 + 托盘内容。
class Settings {
  final List<ProviderInstance> instances;
  final ListLayout layout;
  final TraySettings tray;
  final ThemeChoice themeMode;
  final ResetMode resetMode; // 重置时间:倒计时 / 绝对(主页 + 托盘/菜单栏同时生效)
  final bool alertEnabled; // 通知总开关(默认开)
  final int alertThreshold; // 提醒阈值(百分比,默认 90;超阈值与恢复共用此边界)
  final Set<String> alertOverWindows; // 超阈值通知监听的窗口(默认 5h+7d)
  final Set<String> alertRecoverWindows; // 额度恢复通知监听的窗口(默认空=关)
  // 后台拉取节奏(喂给核心 poll 配置):
  final int pollPassiveSecs; // 被动刷新间隔(读 sub2api 缓存,始终开;默认 60s)
  final bool pollActiveEnabled; // 自动强制回源开关(有自动化特征,默认关)
  final int pollActiveSecs; // 自动回源间隔(仅 pollActiveEnabled 时生效;默认 600s=10m)
  // 主面板小时用量图表(每站点,按账户着色):
  final bool chartEnabled; // 是否拉取并展示小时时序(关=零额外请求,默认开)
  final ChartRange chartRange; // 显示时间跨度(默认 24h;UI 裁剪,不影响 core 拉取窗口)
  final ChartType chartType; // 样式:柱状图 / 曲线图(默认柱状图;纯 UI)
  final ChartGroupBy chartGroupBy; // 分组维度:账户/api_key/模型/用户/分组(默认账户;纯 UI)
  final ChartMetric chartMetric; // 度量:token 量 / 花费(默认 token;纯 UI)
  final int? chartHeatmapYear; // 热力图年份:null=最近 6 个月;否则某一整年(纯 UI)
  final String? chartHeatmapValue; // 热力图选中的维度值:null/''=全部(聚合);否则某维度值(纯 UI)

  // 调试:客户端读流量采样(运行时开关,通过 FFI 控制;这里仅持久化开关与上限)。
  /// 文件日志开关(默认关)。排查问题时打开重现一次,日志与 usage.db 同目录。
  /// 进 toConfigJson → 会重启核心(日志是在 core 初始化时打开的)。
  final bool fileLogEnabled;
  final bool debugSampling; // 是否开启采样(默认关)
  final int debugMaxSamples; // 最大采样次数(默认 200000)
  final int debugMaxMemMB; // 采样内存上限(MB,默认 32)

  const Settings({
    this.instances = const [],
    this.layout = ListLayout.grouped,
    this.tray = const TraySettings(),
    this.themeMode = ThemeChoice.system,
    this.resetMode = ResetMode.countdown,
    this.alertEnabled = true,
    this.alertThreshold = 90,
    this.alertOverWindows = _kDefaultOverWindows,
    this.alertRecoverWindows = const <String>{},
    this.pollPassiveSecs = 60,
    this.pollActiveEnabled = false,
    this.pollActiveSecs = 600,
    this.chartEnabled = true,
    this.chartRange = ChartRange.h24,
    this.chartType = ChartType.bar,
    this.chartGroupBy = ChartGroupBy.account,
    this.chartMetric = ChartMetric.tokens,
    this.chartHeatmapYear,
    this.chartHeatmapValue,
    this.fileLogEnabled = false,
    this.debugSampling = false,
    this.debugMaxSamples = 200000,
    this.debugMaxMemMB = 32,
  });

  // 至少有一个「已启用且已配置」的实例才算可用;全部禁用 → 视为未配置(壳回到设置页)。
  bool get configured => instances.any((i) => i.enabled && i.configured);

  /// 当前图表视图控件打包(供主面板控件条读取)。
  ChartView get chartView => ChartView(
        groupBy: chartGroupBy,
        type: chartType,
        range: chartRange,
        metric: chartMetric,
        heatmapYear: chartHeatmapYear,
        heatmapValue: chartHeatmapValue,
      );

  /// 把一个 ChartView 合并回 Settings(纯 UI 字段;年份/值可置 null)。
  Settings withChartView(ChartView v) => copyWith(
        chartGroupBy: v.groupBy,
        chartType: v.type,
        chartRange: v.range,
        chartMetric: v.metric,
        chartHeatmapYear: v.heatmapYear,
        chartHeatmapValue: v.heatmapValue,
      );

  Settings copyWith({
    List<ProviderInstance>? instances,
    ListLayout? layout,
    TraySettings? tray,
    ThemeChoice? themeMode,
    ResetMode? resetMode,
    bool? alertEnabled,
    int? alertThreshold,
    Set<String>? alertOverWindows,
    Set<String>? alertRecoverWindows,
    int? pollPassiveSecs,
    bool? pollActiveEnabled,
    int? pollActiveSecs,
    bool? chartEnabled,
    ChartRange? chartRange,
    ChartType? chartType,
    ChartGroupBy? chartGroupBy,
    ChartMetric? chartMetric,
    // 可空热力图字段用哨兵区分「不改」与「显式置 null」(copyWith 的经典难点)。
    Object? chartHeatmapYear = _kNoChange,
    Object? chartHeatmapValue = _kNoChange,
    bool? fileLogEnabled,
    bool? debugSampling,
    int? debugMaxSamples,
    int? debugMaxMemMB,
  }) =>
      Settings(
        instances: instances ?? this.instances,
        layout: layout ?? this.layout,
        tray: tray ?? this.tray,
        themeMode: themeMode ?? this.themeMode,
        resetMode: resetMode ?? this.resetMode,
        alertEnabled: alertEnabled ?? this.alertEnabled,
        alertThreshold: alertThreshold ?? this.alertThreshold,
        alertOverWindows: alertOverWindows ?? this.alertOverWindows,
        alertRecoverWindows: alertRecoverWindows ?? this.alertRecoverWindows,
        pollPassiveSecs: pollPassiveSecs ?? this.pollPassiveSecs,
        pollActiveEnabled: pollActiveEnabled ?? this.pollActiveEnabled,
        pollActiveSecs: pollActiveSecs ?? this.pollActiveSecs,
        chartEnabled: chartEnabled ?? this.chartEnabled,
        chartRange: chartRange ?? this.chartRange,
        chartType: chartType ?? this.chartType,
        chartGroupBy: chartGroupBy ?? this.chartGroupBy,
        chartMetric: chartMetric ?? this.chartMetric,
        chartHeatmapYear: chartHeatmapYear == _kNoChange
            ? this.chartHeatmapYear
            : chartHeatmapYear as int?,
        chartHeatmapValue: chartHeatmapValue == _kNoChange
            ? this.chartHeatmapValue
            : chartHeatmapValue as String?,
        fileLogEnabled: fileLogEnabled ?? this.fileLogEnabled,
        debugSampling: debugSampling ?? this.debugSampling,
        debugMaxSamples: debugMaxSamples ?? this.debugMaxSamples,
        debugMaxMemMB: debugMaxMemMB ?? this.debugMaxMemMB,
      );

  /// 已配置实例 → (唯一展示名, 实例)。唯一名规则与核心 facade 去重一致(避免 key 串号),
  /// 也与 poller 盖到 pulse.instance 上的名字一致 —— 主页据此把实例名匹配到 URL。
  List<MapEntry<String, ProviderInstance>> _uniqueInstances() {
    final used = <String>{};
    final out = <MapEntry<String, ProviderInstance>>[];
    for (var i = 0; i < instances.length; i++) {
      final inst = instances[i];
      // 未配置或已禁用都不进核心配置,也不参与主面板的 URL 与图表匹配。
      if (!inst.configured || !inst.enabled) continue;
      final name = inst.name.trim();
      final base = name.isEmpty ? '${inst.type.key} ${i + 1}' : name;
      var unique = base;
      var k = 2;
      while (used.contains(unique)) {
        unique = '$base ($k)';
        k++;
      }
      used.add(unique);
      out.add(MapEntry(unique, inst));
    }
    return out;
  }

  /// 构造核心配置 JSON。
  String toConfigJson() {
    final providers = <Map<String, dynamic>>[];
    for (final e in _uniqueInstances()) {
      final inst = e.value;
      providers.add({
        'type': inst.type.key,
        'name': e.key,
        'base_url': inst.baseUrl.trim(),
        'api_key': inst.apiKey.trim(),
        // 出站代理(http/https/socks5;空=直连):属连接配置,改它必须重启核心,故在此。
        if (inst.proxy.trim().isNotEmpty) 'proxy': inst.proxy.trim(),
        // 不按 status 过滤:账户限流后 sub2api 会把它改成非 active(自动停用),
        // 过滤会让它从列表消失(网页仍可见)。拉全部账户,真实状态由 UI 状态点体现。
        // 拉取节奏来自设置:被动刷新固定开;自动回源默认关(active_interval=0s 即关)。
        'poll': {
          'passive_interval': '${pollPassiveSecs}s',
          'active_interval': pollActiveEnabled ? '${pollActiveSecs}s' : '0s',
        },
      });
    }
    return jsonEncode({
      'providers': providers,
      // 小时图表:enabled 决定 core 是否额外拉 trend;range_hours 固定取最大跨度,
      // UI 再按 chartRange 裁剪 → 改跨度/样式不改本 JSON,核心不重启、用量不刷新(#4)。
      'chart': {
        'enabled': chartEnabled,
        'range_hours': kChartFetchHours,
        // keep_all:永不淘汰、保留全部历史(热力图需拉全量年份数据)。此项一开,
        // core 反复补拉可把覆盖水位一路推到最早事件;本地库只增不删。
        'keep_all': true,
      },
      // 文件日志(默认关)。注意它在 toConfigJson 里 → 改这一项会重启核心,
      // 这是刻意的:日志是在 core 初始化时打开的,不重启拿不到。
      'log': {'enabled': fileLogEnabled},
    });
  }

  /// 实例(唯一展示名,与 pulse.instance 一致)→ 后台源站 URL(scheme://host[:port],去路径)。
  /// 供主页把实例名做成"点击打开后台"超链接。
  Map<String, String> instanceUrls() {
    final out = <String, String>{};
    for (final e in _uniqueInstances()) {
      final origin = _originOf(e.value.baseUrl.trim());
      if (origin.isNotEmpty) out[e.key] = origin;
    }
    return out;
  }

  /// 支持用量图表的实例唯一展示名(与 pulse.instance 一致)。
  Set<String> chartInstances() => {
        for (final e in _uniqueInstances())
          if (e.value.type.hasUsageLog) e.key,
      };

  Map<String, dynamic> toJson() => {
        'instances': instances.map((e) => e.toJson()).toList(),
        'layout': layout.name,
        'tray': tray.toJson(),
        'theme_mode': themeMode.name,
        'reset_mode': resetMode.name,
        'alert_enabled': alertEnabled,
        'alert_threshold': alertThreshold,
        'alert_over_windows': alertOverWindows.toList(),
        'alert_recover_windows': alertRecoverWindows.toList(),
        'poll_passive_secs': pollPassiveSecs,
        'poll_active_enabled': pollActiveEnabled,
        'poll_active_secs': pollActiveSecs,
        'chart_enabled': chartEnabled,
        'chart_range': chartRange.name,
        'chart_type': chartType.name,
        'chart_group_by': chartGroupBy.name,
        'chart_metric': chartMetric.name,
        if (chartHeatmapYear != null) 'chart_heatmap_year': chartHeatmapYear,
        if (chartHeatmapValue != null && chartHeatmapValue!.isNotEmpty)
          'chart_heatmap_value': chartHeatmapValue,
        'file_log_enabled': fileLogEnabled,
        'debug_sampling': debugSampling,
        'debug_max_samples': debugMaxSamples,
        'debug_max_mem_mb': debugMaxMemMB,
      };

  factory Settings.fromJson(Map<String, dynamic> j) => Settings(
        instances: ((j['instances'] as List?) ?? const [])
            .map((e) => ProviderInstance.fromJson(e as Map<String, dynamic>))
            .toList(),
        layout: ListLayout.values.firstWhere(
          (l) => l.name == j['layout'],
          orElse: () => ListLayout.grouped,
        ),
        tray: j['tray'] != null
            ? TraySettings.fromJson(j['tray'] as Map<String, dynamic>)
            : const TraySettings(),
        themeMode: ThemeChoice.values.firstWhere(
          (t) => t.name == j['theme_mode'],
          orElse: () => ThemeChoice.system,
        ),
        resetMode: ResetMode.values.firstWhere(
          (r) => r.name == j['reset_mode'],
          orElse: () => ResetMode.countdown,
        ),
        alertEnabled: j['alert_enabled'] as bool? ?? true,
        alertThreshold: (j['alert_threshold'] as num?)?.toInt() ?? 90,
        alertOverWindows:
            _parseWindowSet(j['alert_over_windows'], _kDefaultOverWindows),
        alertRecoverWindows:
            _parseWindowSet(j['alert_recover_windows'], const <String>{}),
        pollPassiveSecs: (j['poll_passive_secs'] as num?)?.toInt() ?? 60,
        pollActiveEnabled: j['poll_active_enabled'] as bool? ?? false,
        pollActiveSecs: (j['poll_active_secs'] as num?)?.toInt() ?? 600,
        chartEnabled: j['chart_enabled'] as bool? ?? true,
        chartRange: ChartRange.values.firstWhere(
          (c) => c.name == j['chart_range'],
          orElse: () => ChartRange.h24,
        ),
        chartType: ChartType.values.firstWhere(
          (t) => t.name == j['chart_type'],
          orElse: () => ChartType.bar,
        ),
        chartGroupBy: ChartGroupBy.values.firstWhere(
          (g) => g.name == j['chart_group_by'],
          orElse: () => ChartGroupBy.account,
        ),
        chartMetric: ChartMetric.values.firstWhere(
          (m) => m.name == j['chart_metric'],
          orElse: () => ChartMetric.tokens,
        ),
        chartHeatmapYear: (j['chart_heatmap_year'] as num?)?.toInt(),
        chartHeatmapValue: j['chart_heatmap_value'] as String?,
        fileLogEnabled: j['file_log_enabled'] as bool? ?? false,
        debugSampling: j['debug_sampling'] as bool? ?? false,
        debugMaxSamples: (j['debug_max_samples'] as num?)?.toInt() ?? 200000,
        debugMaxMemMB: (j['debug_max_mem_mb'] as num?)?.toInt() ?? 32,
      );
}

/// 从 baseUrl 取源站 "scheme://host[:port]"(去掉路径);无 scheme 时按 https 处理。
/// 无法解析(无 host)返回空串。
String _originOf(String raw) {
  if (raw.isEmpty) return '';
  final s = (raw.startsWith('http://') || raw.startsWith('https://'))
      ? raw
      : 'https://$raw';
  final u = Uri.tryParse(s);
  if (u == null || u.host.isEmpty) return '';
  return '${u.scheme}://${u.host}${u.hasPort ? ':${u.port}' : ''}';
}

/// 持久化:整个 Settings 存成一个 JSON;兼容迁移旧的单实例键。
class SettingsStore {
  static const _kSettings = 'qp.settings';
  static const _kOldBaseUrl = 'qp.base_url';
  static const _kOldApiKey = 'qp.api_key';

  static Future<Settings> load() async {
    final p = await SharedPreferences.getInstance();
    final raw = p.getString(_kSettings);
    if (raw != null && raw.isNotEmpty) {
      try {
        return Settings.fromJson(jsonDecode(raw) as Map<String, dynamic>);
      } catch (_) {
        // 损坏 → 落到迁移/空
      }
    }
    // 迁移旧的单实例配置
    final oldUrl = p.getString(_kOldBaseUrl) ?? '';
    final oldKey = p.getString(_kOldApiKey) ?? '';
    if (oldUrl.isNotEmpty || oldKey.isNotEmpty) {
      return Settings(instances: [
        ProviderInstance(id: 'i1', name: 'sub2api', baseUrl: oldUrl, apiKey: oldKey),
      ]);
    }
    return const Settings();
  }

  static Future<void> save(Settings s) async {
    final p = await SharedPreferences.getInstance();
    await p.setString(_kSettings, jsonEncode(s.toJson()));
  }
}
