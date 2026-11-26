import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_acrylic/flutter_acrylic.dart';
import 'package:screen_retriever/screen_retriever.dart';
import 'package:window_manager/window_manager.dart';

// 共享层:模型 / UI / 状态 / 桥接全部来自 ui 包
import 'package:quota_pulse_ui/quota_pulse_ui.dart';

import 'autostart.dart'; // 开机自启动(macOS:LaunchAgent)
import 'menu_bar.dart'; // 自定义菜单栏状态项(替代 tray_manager,支持丝滑滚动)

/// 弹层固定宽(WindowOptions 与居中定位共用同一常量)。高度由内容动态自适应(见 _onContentHeight)。
const double kPanelWidth = 460.0;

/// App 生效明暗:跟随「主题」设置(system 时解析系统平台明暗)。
bool effectiveDark(ThemeChoice mode) => switch (mode) {
      ThemeChoice.light => false,
      ThemeChoice.dark => true,
      ThemeChoice.system =>
        WidgetsBinding.instance.platformDispatcher.platformBrightness ==
            Brightness.dark,
    };

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await windowManager.ensureInitialized();
  await Window.initialize(); // flutter_acrylic

  final windowOptions = WindowOptions(
    size: const Size(kPanelWidth, 600),
    backgroundColor: Colors.transparent, // 透出毛玻璃
    skipTaskbar: true,
    titleBarStyle: TitleBarStyle.hidden,
    windowButtonVisibility: false,
    alwaysOnTop: true,
  );
  await windowManager.waitUntilReadyToShow(windowOptions, () async {
    await windowManager.setAsFrameless();
    await windowManager.setBackgroundColor(Colors.transparent);
    await windowManager.setSkipTaskbar(true);
    await windowManager.setAlwaysOnTop(true);
    await windowManager.hide(); // 菜单栏应用:启动即隐藏,点图标才弹出
  });

  // 毛玻璃:macOS 用 popover 弹层材质(降级可改 WindowEffect.solid)。
  // dark 跟随 App 生效明暗(主题设置,而非启动瞬间的系统明暗);之后由 Shell 在主题 /
  // 系统明暗变化时重套。否则浅色主题会叠在深色窗材质上,半透 GlassCard 被压暗。
  final settings = await SettingsStore.load();
  await Window.setEffect(
      effect: WindowEffect.popover, dark: effectiveDark(settings.themeMode));
  await UsageAlerter.setup(); // 通知后端初始化(一次)

  final seed = await loadAccentColor(); // 跟随系统强调色
  runApp(QuotaPulseApp(source: FfiPulseSource(), settings: settings, seed: seed));
}

class QuotaPulseApp extends StatefulWidget {
  const QuotaPulseApp({
    super.key,
    required this.source,
    required this.settings,
    required this.seed,
  });

  final PulseSource source;
  final Settings settings;
  final Color seed;

  @override
  State<QuotaPulseApp> createState() => _QuotaPulseAppState();
}

class _QuotaPulseAppState extends State<QuotaPulseApp> {
  late ThemeMode _themeMode = widget.settings.themeMode.toThemeMode();

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: buildAppTheme(seed: widget.seed, brightness: Brightness.light),
      darkTheme: buildAppTheme(seed: widget.seed, brightness: Brightness.dark),
      themeMode: _themeMode, // 可设置;默认跟随系统
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          textScaler: MediaQuery.textScalerOf(context)
              .clamp(minScaleFactor: 1.0, maxScaleFactor: 1.3),
        ),
        child: child!,
      ),
      home: Shell(
        source: widget.source,
        initialSettings: widget.settings,
        onThemeModeChanged: (m) => setState(() => _themeMode = m),
      ),
    );
  }
}

enum _View { list, settings, debug }

class Shell extends StatefulWidget {
  const Shell({
    super.key,
    required this.source,
    required this.initialSettings,
    required this.onThemeModeChanged,
  });

  final PulseSource source;
  final Settings initialSettings;
  final void Function(ThemeMode) onThemeModeChanged;

  @override
  State<Shell> createState() => _ShellState();
}

class _ShellState extends State<Shell> with WindowListener, WidgetsBindingObserver {
  late Settings _settings = widget.initialSettings;
  PulseController? _controller;
  final _alerter = UsageAlerter(); // 用量阈值提醒
  _View _view = _View.list;
  // 面板当前是否真的在屏上。启动时两个壳都先 windowManager.hide(),所以初值是 false。
  // 不能靠 PulseController 的默认值 —— controller 是 _startCore 里才创建的,
  // 而图表 widget 从第一帧起就挂着定时器了。
  bool _popoverVisible = false;
  String? _error;
  bool _autostartEnabled = false; // 开机自启动:真值以 OS 为准,启动时查询
  bool _debugOpen = false; // 调试面板打开时:窗口放大 + 失焦不自动收起

  // 菜单栏滚动参数由设置映射(macOS 专属、可在设置页实时调):
  //   速度 tickerMs(ms/字,20-1000)→ pps(点/秒);宽度 tickerWidth(字,8-40)→ 点。
  double get _scrollPps => 8000.0 / _settings.tray.tickerMs.clamp(20, 1000);
  double get _scrollWidth => _settings.tray.tickerWidth.clamp(8, 40) * 9.0;

  PulseSource get _source => widget.source;

  @override
  void initState() {
    super.initState();
    windowManager.addListener(this);
    WidgetsBinding.instance.addObserver(this); // 跟随系统明暗(themeMode=system 时)
    Autostart.isEnabled().then((v) {
      if (mounted) setState(() => _autostartEnabled = v);
    });
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await _initMenuBar();
      if (_settings.configured) {
        _startCore(_settings);
      } else {
        setState(() => _view = _View.settings);
        await _showPopover(); // 首次运行:弹出让用户填连接信息
      }
    });
  }

  @override
  void dispose() {
    windowManager.removeListener(this);
    WidgetsBinding.instance.removeObserver(this);
    _controller?.dispose();
    super.dispose();
  }

  // 系统明暗变化(themeMode=system 时):重套窗材质以跟随。
  @override
  void didChangePlatformBrightness() => _applyWindowEffect();

  // 窗口材质(popover)的明暗跟随 App 生效明暗:启动时 main 已套过一次,
  // 之后主题设置 / 系统明暗变化都要重套,否则浅色主题叠在深色材质上被压暗。
  Future<void> _applyWindowEffect() => Window.setEffect(
      effect: WindowEffect.popover, dark: effectiveDark(_settings.themeMode));

  // ---------- 菜单栏(自定义状态项) ----------

  Future<void> _initMenuBar() async {
    MacMenuBar.onClick = _toggle;
    MacMenuBar.onMenu = _onMenu;
    final icon = (await rootBundle.load('assets/tray_icon.png')).buffer.asUint8List();
    final menu = <Map<String, dynamic>>[
      {'key': 'refresh', 'label': '刷新'},
      {'separator': true},
      {'key': 'settings', 'label': '设置…'},
      {'key': 'quit', 'label': '退出 quota-pulse'},
    ];
    // 通道偶发未就绪 → 重试几次,直到原生把状态项建出来。
    for (var i = 0; i < 20; i++) {
      try {
        await MacMenuBar.setup(icon: icon, menu: menu);
        _updateTray();
        return;
      } catch (_) {
        await Future.delayed(const Duration(milliseconds: 150));
      }
    }
  }

  Future<void> _toggle() async {
    if (await windowManager.isVisible()) {
      await _hidePopover();
    } else {
      await _showPopover();
    }
  }

  Future<void> _onMenu(String key) async {
    switch (key) {
      case 'refresh':
        _controller?.refreshNow();
        break;
      case 'settings':
        setState(() => _view = _View.settings);
        await _showPopover();
        break;
      case 'quit':
        await _quit();
        break;
    }
  }

  // ---------- 窗口(弹层) ----------

  Future<void> _showPopover() async {
    // 兜底:用最近一次上报的内容高度重新应用一次窗口高。
    // MeasureSize 只在尺寸**变化**时回调,所以万一某次 setSize 落错了(或被乱序覆盖),
    // 内容稳定之后就再没有人来纠正 —— 用户会永久看到一个矮窗口且无法自愈。
    // 这里每次显示都重算一遍,把「不可恢复」降级成「打开一次就好」。
    // 走 _onContentHeight 本身,自然领到新序号,与在途的上报正确排序。
    if (_lastContentH > 0) await _onContentHeight(_lastContentH);
    await _positionUnderTray();
    await windowManager.show();
    await windowManager.focus();
    _source.setForeground(true); // 喂给 Go poller 的调度信号(提高回源频率)
    _popoverVisible = true;
    _controller?.setVisible(true); // 喂给 UI 侧:恢复 2s 快照 + 允许图表查询
  }

  /// 贴到菜单栏图标正下方、水平居中(图标落在弹层上沿中点);拿不到位置则回退右上角。
  Future<void> _positionUnderTray() async {
    try {
      final icon = await MacMenuBar.getFrame();
      if (icon == null) {
        await windowManager.setAlignment(Alignment.topRight);
        return;
      }
      const w = kPanelWidth; // = WindowOptions.size.width
      var x = icon.center.dx - w / 2;
      final y = icon.bottom + 6;
      final sw = await _screenWidth();
      if (sw != null) {
        final maxX = sw - w - 6;
        x = x.clamp(6.0, maxX > 6 ? maxX : 6.0).toDouble();
      }
      await windowManager.setPosition(Offset(x, y));
    } catch (_) {
      await windowManager.setAlignment(Alignment.topRight);
    }
  }

  double? _cachedScreenW;
  Future<double?> _screenWidth() async {
    if (_cachedScreenW != null) return _cachedScreenW;
    try {
      _cachedScreenW = (await screenRetriever.getPrimaryDisplay()).size.width;
    } catch (_) {}
    return _cachedScreenW;
  }

  // ---- 弹层高度随内容自适应(顶锚向下生长,超工作区高才封顶滚动) ----

  double? _cachedVisibleH;
  double _lastPanelH = 0; // 上次 setSize 的高(防抖)
  int _heightSeq = 0; // 内容高度上报序号(丢弃乱序完成的过期上报)
  double _lastContentH = 0; // 最近一次上报的内容固有高(兜底重应用用)

  /// 工作区可用高上限(留边)。取不到时回退一个保守值。
  Future<double>? _capInFlight; // 并发去重:多次上报撞在一起时只发一个平台请求

  Future<double> _capHeight() {
    if (_cachedVisibleH != null) {
      final vh = _cachedVisibleH!;
      return Future<double>.value((vh - 60).clamp(300.0, vh));
    }
    return _capInFlight ??= () async {
      try {
        final d = await screenRetriever.getPrimaryDisplay();
        _cachedVisibleH = d.visibleSize?.height ?? d.size.height;
      } catch (_) {
        // 取不到就这次先用兜底值,不写缓存 → 下次还会再试
      } finally {
        _capInFlight = null;
      }
      final vh = _cachedVisibleH ?? 900.0;
      return (vh - 60).clamp(300.0, vh);
    }();
  }

  /// PopoverPage 上报内容固有高 → 把窗口高调到 clamp(h, 260, cap),仅列表视图生效、防抖。
  /// 切到设置页,并顺带重新定位一次窗口。
  ///
  /// 设置页不参与 [_onContentHeight](它不上报内容固有高),几何完全继承列表页留下的那份 ——
  /// 万一那份是错的,设置页自己没有任何纠正机会,只能等用户退回列表才恢复。
  /// 这里补一次定位,让它能自愈。
  Future<void> _gotoSettings() async {
    setState(() => _view = _View.settings);
    await _positionUnderTray();
  }

  Future<void> _onContentHeight(double h) async {
    _lastContentH = h; // 记住最近一次上报,供显示面板时兜底重应用
    if (_view != _View.list) return;
    // 序号守卫:本方法是 async 的(要先拿工作区高),而内容高度会在短时间内上报**多次** ——
    // 图表从「加载中…」占位换成真图表、每个实例各换一轮。多个并发调用的 await 完成顺序
    // 不保证与上报顺序一致,一旦「占位那一次」最后落地,窗口就被钉死在矮尺寸上;
    // 而 MeasureSize 只在尺寸**变化**时才回调,此后内容高度稳定,再没有人来纠正它 ——
    // 表现就是「窗口一直矮、等多久都不长高,必须滚动才能看全」。
    final seq = ++_heightSeq;
    final cap = await _capHeight();
    if (seq != _heightSeq) return; // 已被更新的上报取代,这次作废
    final target = (h + 2).clamp(260.0, cap); // +2 余量防亚像素溢出误出滚动条
    if ((target - _lastPanelH).abs() < 2) return;
    _lastPanelH = target;
    await windowManager.setSize(Size(kPanelWidth, target));
    // **resize 之后必须无条件重新定位**,哪怕这一发已经被更新的上报取代。
    // 窗口是「底部贴托盘、向上生长」的,尺寸变了不重新定位,几何就错位
    // (表现:顶部那一行渲染不出来,但控件其实还在、点得到)。
    // 曾经想当然地交给抢占者去定位,但抢占者的目标高度若落在下面那个 <2 的防抖区间,
    // 它会在定位之前就 return —— 那次 setSize 就永远没有配套定位了。
    await _positionUnderTray();
  }

  Future<void> _hidePopover() async {
    _source.setForeground(false);
    // 面板看不见了:快照降频到 10s,图表只读缓存、不再发起几秒的聚合。
    // 注意**不是停表** —— 托盘 tooltip / 跑马灯都挂在快照通知上,停了就不再更新。
    _popoverVisible = false;
    _controller?.setVisible(false);
    await windowManager.hide();
  }

  @override
  void onWindowBlur() {
    if (_debugOpen) return; // 调试面板是独立视图,失焦不收起
    _hidePopover(); // 点击弹层外即收起(popover 行为)
  }

  // ---------- 核心生命周期 ----------

  void _startCore(Settings s) {
    try {
      _source.stop();
    } catch (_) {}
    try {
      _source.init(s.toConfigJson());
      _source.start();
      if (_controller == null) {
        _controller = PulseController(_source);
        _controller!.addListener(_onPulse);
      }
      // 核心被重建了:新引擎的图表版本号从 0 重新计数,会和旧缓存里的版本号撞车,
      // 不清就会永久命中过期缓存(改实例名同理 —— 它也走这条路径)。
      // 以壳的真实可见态为准,别依赖 controller 的默认值。
      // 必须在 startPolling() 之前:此时 _timer 还是 null,不会白重排一次定时器。
      _controller!.setVisible(_popoverVisible);
      _controller!.invalidateCharts();
      _controller!.startPolling();
      _applyDebug(); // 重启核心后按持久化配置重挂调试采样
      _error = null;
    } catch (e) {
      _error = e.toString();
    }
    if (mounted) setState(() {});
  }

  // 菜单栏内容:全部账户 → 拼一行交给原生做流水屏滚动;否则静态显示。
  // 滚不滚由原生按"放不放得下"决定;速度/宽度来自设置(实时)。
  void _updateTray() {
    final pulses = _controller?.pulses ?? const <AccountPulse>[];
    final tray = _settings.tray;
    final rm = _settings.resetMode;
    // 全部账户 / 指定账户(多选)统一取展示集合,拼成一行交给原生。
    final accounts = trayAccounts(pulses, tray);
    final windows = displayWindowIds(tray); // 按设置显示 5h / 7d(可多选)
    final text = accounts.isEmpty
        ? 'quota-pulse'
        : accounts
            .map((a) => renderTrayAccountLine(a,
                metric: tray.metric, resetMode: rm, windows: windows))
            .join('   ·   ');
    // 是否滚动完全交给原生按"放不放得下"判定(contentWidth > width):哪怕只有
    // 一个账户,只要单行超出可见宽也要滚,否则会一直只露出半截信息。
    const scroll = true;
    MacMenuBar.setTicker(text, scroll: scroll, pps: _scrollPps, width: _scrollWidth);
  }

  void _onPulse() {
    _alerter.check(_controller?.pulses ?? const <AccountPulse>[], _settings);
    _updateTray();
    if (mounted) setState(() {});
  }

  Future<void> _saveSettings(Settings s) async {
    // 仅当实例配置(toConfigJson)变化才重启核心,避免布局/主题/托盘改动触发全局刷新。
    final coreChanged = _settings.toConfigJson() != s.toConfigJson();
    await SettingsStore.save(s);
    setState(() => _settings = s);
    widget.onThemeModeChanged(s.themeMode.toThemeMode());
    _applyWindowEffect(); // 主题可能随保存/导入变化,窗材质同步
    if (coreChanged) {
      _startCore(s);
    }
    setState(() => _view = _View.list);
  }

  // 导入一份完整配置:走 _saveSettings(持久化 + 主题回传 + 按需重启核心 + 切回 list),
  // 再刷新菜单栏文案以反映显示窗口/重置显示等非核心改动。
  Future<void> _onImportConfig(Settings s) async {
    await _saveSettings(s);
    _updateTray();
  }

  void _onThemeChanged(ThemeChoice choice) {
    setState(() => _settings = _settings.copyWith(themeMode: choice));
    widget.onThemeModeChanged(choice.toThemeMode()); // 选中即时生效
    _applyWindowEffect(); // 窗材质即时跟随
    SettingsStore.save(_settings); // 顺手持久化,无需点保存
  }

  Future<void> _onAutostartChanged(bool enable) async {
    try {
      await Autostart.setEnabled(enable);
    } catch (_) {}
    final now = await Autostart.isEnabled(); // 以 OS 实际状态回填开关
    if (mounted) setState(() => _autostartEnabled = now);
  }

  // 布局 / 托盘:改动即时生效 + 持久化(无需"保存并连接")。
  void _onLayoutChanged(ListLayout layout) {
    setState(() => _settings = _settings.copyWith(layout: layout));
    SettingsStore.save(_settings);
  }

  void _onTrayChanged(TraySettings tray) {
    setState(() => _settings = _settings.copyWith(tray: tray));
    SettingsStore.save(_settings);
    _updateTray(); // 即时把新文字/速度/宽度发给原生菜单栏
  }

  // 重置显示(倒计时/绝对):主页随 setState 重建,托盘/菜单栏即时重渲染。
  void _onResetModeChanged(ResetMode mode) {
    setState(() => _settings = _settings.copyWith(resetMode: mode));
    SettingsStore.save(_settings);
    _updateTray();
  }

  // 用量提醒(总开关/阈值/各类监听窗口):即时持久化;下一次快照检测即按新设置生效。
  void _onAlertChanged(
      bool enabled, int threshold, Set<String> over, Set<String> recover) {
    setState(() => _settings = _settings.copyWith(
          alertEnabled: enabled,
          alertThreshold: threshold,
          alertOverWindows: over,
          alertRecoverWindows: recover,
        ));
    SettingsStore.save(_settings);
    // 快照脏检查之后 _onPulse 只在快照**真变**时才跑,而 _alerter.check 是唯一的告警入口。
    // 不在这里立刻按当前快照重判一次的话:改阈值/改监听窗口要等到下一次快照变化才生效,
    // 而且刚开启告警时,那一拍会被 alerter 当成 seed 静默吞掉 —— 真告警直接丢失。
    _alerter.check(_controller?.pulses ?? const <AccountPulse>[], _settings);
  }

  // 后台拉取节奏改动:持久化并重启核心(poll 配置进 toConfigJson,只能重新 init 生效)。
  void _onPollChanged(int passiveSecs, bool activeEnabled, int activeSecs) {
    final s = _settings.copyWith(
      pollPassiveSecs: passiveSecs,
      pollActiveEnabled: activeEnabled,
      pollActiveSecs: activeSecs,
    );
    SettingsStore.save(s);
    setState(() => _settings = s);
    if (s.configured) _startCore(s); // 已配置才有核心可重启
  }

  // 设置页:图表开关。仅它进 toConfigJson,变化才重启核心(跨度/维度/样式纯 UI)。
  // 文件日志开关:在 toConfigJson 里 → 必须重启核心才生效(日志在 core 初始化时打开)。
  void _onFileLogChanged(bool enabled) {
    if (enabled == _settings.fileLogEnabled) return;
    final s = _settings.copyWith(fileLogEnabled: enabled);
    SettingsStore.save(s);
    setState(() => _settings = s);
    if (s.configured) _startCore(s);
  }

  void _onChartChanged(bool enabled) {
    final enabledChanged = enabled != _settings.chartEnabled;
    final s = _settings.copyWith(chartEnabled: enabled);
    SettingsStore.save(s);
    setState(() => _settings = s);
    if (enabledChanged && s.configured) _startCore(s);
  }

  // 实例启用/禁用即时生效:持久化 + 仅当核心配置变化时重启(不导航,留在设置页)。
  // 不卡 configured 门槛 —— 禁用最后一个实例时也要重启成空 providers,真正停掉其轮询。
  void _onInstancesChanged(Settings s) {
    final coreChanged = _settings.toConfigJson() != s.toConfigJson();
    SettingsStore.save(s);
    setState(() => _settings = s);
    if (coreChanged) _startCore(s);
    _updateTray(); // 账户集变了,刷新菜单栏
  }

  // 主面板视图控件:维度 + 样式(柱/线/热力图)+ 跨度 + 度量 + 热力图年份/值。
  // 纯 UI,持久化 + 重渲染,不重启核心(这些字段不进 toConfigJson)。
  void _onChartViewChanged(ChartView v) {
    final s = _settings.withChartView(v);
    SettingsStore.save(s);
    setState(() => _settings = s);
  }

  // 调试:客户端读流量采样。开关/上限改动即持久化并调 FFI;开关或上限变化都以新配置重开采样。
  void _onDebugChanged(bool enabled, int maxSamples, int maxMemMB) {
    final s = _settings.copyWith(
      debugSampling: enabled,
      debugMaxSamples: maxSamples,
      debugMaxMemMB: maxMemMB,
    );
    SettingsStore.save(s);
    setState(() => _settings = s);
    _applyDebug();
  }

  // 把当前调试采样配置下发到核心(壳持久化的开关/上限 → FFI)。
  void _applyDebug() {
    try {
      _source.debugSet(
        enabled: _settings.debugSampling,
        maxSamples: _settings.debugMaxSamples,
        maxMemBytes: _settings.debugMaxMemMB * 1024 * 1024,
      );
    } catch (_) {}
  }

  // 打开调试面板:放大窗口居中、标记独立视图(失焦不收起)。
  Future<void> _openDebug() async {
    setState(() {
      _debugOpen = true;
      _view = _View.debug;
    });
    await windowManager.setSize(const Size(760, 560));
    await windowManager.setAlignment(Alignment.center);
    await windowManager.show();
    await windowManager.focus();
    _source.setForeground(true);
  }

  // 关闭调试面板:恢复弹层尺寸并贴回菜单栏下方,回到设置页。
  Future<void> _closeDebug() async {
    setState(() {
      _debugOpen = false;
      _view = _View.settings;
    });
    _lastPanelH = 0; // 让回到列表后重新按内容量高
    await windowManager.setSize(const Size(kPanelWidth, 600));
    await _positionUnderTray();
  }

  Future<void> _quit() async {
    try {
      _source.stop();
    } catch (_) {}
    try {
      _source.shutdown(); // 停掉图表查询用的后台 isolate
    } catch (_) {}
    await MacMenuBar.destroy();
    exit(0);
  }

  // ---------- UI ----------

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.transparent, // 透出毛玻璃,卡片自绘圆角
      body: GlassCard(child: _content()),
    );
  }

  Widget _content() {
    if (_view == _View.debug) {
      return DebugPanel(
        enabled: _settings.debugSampling,
        maxSamples: _settings.debugMaxSamples,
        maxMemMB: _settings.debugMaxMemMB,
        onChanged: _onDebugChanged,
        fetchReport: () => _source.debugReportJson(),
        onReset: () => _source.debugReset(),
        onClose: _closeDebug,
      );
    }
    if (_view == _View.settings || !_settings.configured) {
      return SettingsPage(
        initial: _settings,
        accounts: _controller?.pulses ?? const [],
        onSave: _saveSettings,
        onThemeChanged: _onThemeChanged,
        onLayoutChanged: _onLayoutChanged,
        onTrayChanged: _onTrayChanged,
        onResetModeChanged: _onResetModeChanged,
        onAlertChanged: _onAlertChanged,
        onPollChanged: _onPollChanged,
        onChartChanged: _onChartChanged,
        fileLogEnabled: _settings.fileLogEnabled,
        onFileLogChanged: _onFileLogChanged,
        logPath: _source.logPath,
        onTestNotification: () => _alerter.testNotification(),
        onImport: _onImportConfig,
        onInstancesChanged: _onInstancesChanged,
        autostartEnabled: _autostartEnabled,
        onAutostartChanged: _onAutostartChanged,
        debugSampling: _settings.debugSampling,
        debugMaxSamples: _settings.debugMaxSamples,
        debugMaxMemMB: _settings.debugMaxMemMB,
        onDebugChanged: _onDebugChanged,
        onOpenDebug: _openDebug,
        onCancel: _settings.configured ? () => setState(() => _view = _View.list) : null,
      );
    }
    if (_controller == null) {
      return _errorView(_error ?? '核心未启动');
    }
    return PopoverPage(
      controller: _controller!,
      layout: _settings.layout,
      resetMode: _settings.resetMode,
      // 单击主页「重置时间」→ 翻转全局 resetMode(等同设置里的开关,持久化 + 托盘同步)。
      onToggleResetMode: () => _onResetModeChanged(
          _settings.resetMode == ResetMode.absolute
              ? ResetMode.countdown
              : ResetMode.absolute),
      instanceUrls: _settings.instanceUrls(),
      chartInstances: _settings.chartInstances(),
      chartEnabled: _settings.chartEnabled,
      chartRange: _settings.chartRange,
      chartType: _settings.chartType,
      chartGroupBy: _settings.chartGroupBy,
      chartMetric: _settings.chartMetric,
      chartHeatmapYear: _settings.chartHeatmapYear,
      chartHeatmapValue: _settings.chartHeatmapValue,
      onChartViewChanged: _onChartViewChanged,
      onContentHeight: _onContentHeight,
      onRefresh: () => _controller?.refreshNow(),
      onSettings: _gotoSettings,
    );
  }

  Widget _errorView(String msg) => Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(msg, textAlign: TextAlign.center, style: const TextStyle(fontSize: 12, color: Color(0xFFFF3B30))),
              const SizedBox(height: 12),
              FilledButton(
                onPressed: _gotoSettings,
                child: const Text('去设置'),
              ),
            ],
          ),
        ),
      );
}
