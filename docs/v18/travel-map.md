# LifeOS v1.8 · 足迹地图与运作方式重做（方案 §2.5C · `travel-map`）

> 状态：已完成并通过自动化验收；未 `git commit`。日期：2026-12-20。

## 1. 交付范围

| 文件 | 变更 | 说明 |
| --- | --- | --- |
| `app/lib/pages/travel_page.dart` | 重写（1886 行） | 页面主体改为全屏真地图 + 三段式 `DraggableScrollableSheet`；原 v1.7 的全部功能（添加/编辑/删除行程、城市/省份点亮、照片、故事/备注、同行成员、按年份/成员筛选、统计、会员筛选「全家｜我｜选成员」、邀请卡、帮助面板、FAB）均保留。 |
| `app/lib/widgets/travel_interactive_map.dart` | 新建（979 行） | `flutter_map ^8.4.0` + `flutter_map_marker_cluster ^8.4.2` + `latlong2` 实现：底图切换、聚合与城市 Pin、年度航线、悬浮控件、瓦片失败自动降级 / 重试、测试隔离。 |
| `app/test/travel_map_v18_test.dart` | 新建（494 行） | v1.8 自动化验收 8 个用例（7 个 widget + 1 个纯函数组）。 |
| `app/test/travel_page_test.dart` | 最小适配 | 因改版导致的交互/文案差异（见 §6），v1.7 的 17 个用例全部保留并通过。 |
| `app/lib/widgets/travel_map_view.dart` | **未由本任务修改** | 保留原接口与实现，作为离线降级画布 / 手动「离线」样式复用；工作区里该文件已有的 21:36 改动来自其他任务，不属于本任务 diff。 |
| `app/test/trip_scope_v17_test.dart` | **未修改** | 直接通过。 |

没有改 `main.dart`、`tokens.dart`、`app_state.dart`、`api_client.dart` 或其它页面/测试；**无需新增 patch-request**。临时日志已清理。

## 2. 页面结构（`travel_page.dart`）

- **全屏真地图**：`Stack` 底层为 `TravelInteractiveMap`（填满页面），`Scaffold.extendBodyBehindAppBar: true`，透明 AppBar 只保留返回与 `?` 帮助。
- **`DraggableScrollableSheet`**：`initialChildSize / minChildSize = 0.16`、`maxChildSize = 0.88`、`snap: true`、`snapSizes: [0.45, 0.88]`（`kTravelSheetCollapsed/Half/Full`）。抽屉上方区域不拦截地图手势；地图在收起 16% 时露出约 84% 屏幕高度，可自由缩放 / 拖拽 / 旋转（`InteractiveFlag.all`）。
  - **16% 收起**：概览行「点亮 N 省 · M 城」+ 进度环 + 百分比；上滑或点把手展开。
  - **45% 半展开**：筛选条「全家｜我｜选成员」、年份下拉、统计条、邀请卡、城市清单条、按年时间轴 / 照片墙（行程卡片：城市、省份、日期、同行、照片、备注、编辑 / 删除 / 同行操作，全部沿用 v1.7 回调）。
  - **88% 全展开**：完整足迹管理（时间轴 + 城市清单 + 城市故事面板 + 全部添加 / 编辑 / 删除入口）。
  - **把手点击循环**：16% → 45% → 88% → 16%（`_expandSheet` 280ms easeOutCubic；`disableMapAnimations` 时 `jumpTo`）。
- **城市故事**：点城市 Pin / 城市清单条目 → `_selectedCityKey` 记录城市 key → 抽屉 `animateTo(0.88)`，抽屉内渲染 `_CityStoryPanel`（`ValueKey('travel-city-story')`：城市名、省份、行程数、照片墙、该城全部行程、返回按钮 `travel-city-story-back`）；有坐标的城市同时让地图相机 `MapController.move` 到该城并放大（单城 `zoom ≈ 10`，多城按范围适配）。
- **空态**：家族完全没有行程时抽屉显示 `AppEmptyState` +「点亮第一座城市」，地图仍是背景、不显示「+ 点亮」；仅当前筛选为空时显示筛选空态，保留地图与已有控件。
- **离线提示**：手动切到离线样式时 `SnackBar` 仅提示一次（`_offlineNoticeShown`）。

### 筛选口径
全部来自 v1.7 `trip_scope.dart`（`deriveTripScope(...).occurredTrips`）：年份下拉 → `_year`；视图「全家 / 我 / 选成员（多选家庭成员）」→ `_view/_memberIds`。地图 Pin、航线、统计与时间轴使用同一份筛选结果，不各自回读 `state.trips`。

## 3. 真地图（`travel_interactive_map.dart`）

### 3.1 底图样式 `TravelMapStyle`
| 值 | 说明 | URL 模板 |
| --- | --- | --- |
| `positron` | 默认浅色（跟随亮色主题） | `https://{s}.basemaps.cartocdn.com/light_all/{z}/{x}/{y}{r}.png`，子域 `a/b/c`，高分屏 `retinaMode` |
| `darkMatter` | 暗色（跟随暗色主题） | `https://{s}.basemaps.cartocdn.com/dark_all/{z}/{x}/{y}{r}.png` |
| `amap` | 保留的高德国内底图（可选） | `https://webrd0{s}.is.autonavi.com/appmaptile?lang=zh_cn&size=1&scale=1&style=7&x={x}&y={y}&z={z}`，子域 `1/2/3/4` |
| `offline` | 离线矢量画布 `TravelMapView`（不创建 TileLayer） | — |

- 地图右侧竖排悬浮按钮：定位全部（`travel-locate-all`）、切换底图（`travel-map-style`，循环 Positron → Dark Matter → 高德 → 离线 → Positron）、「+ 点亮」（`travel-quick-add`，仅当前视图有行程时显示；回调 `onAddTrip` → 页面 `showTravelEditor`，与 FAB / 空态按钮共用同一入口）。
- 署名：在线样式用 `SimpleAttributionLayer`（`© OpenStreetMap · © CARTO` / `© 高德地图`），显示在抽屉上沿之上、控件之下。
- 相机：初始全国视野（`initialCenter/initialZoom` 可覆盖），`minZoom 2.2 / maxZoom 18`；点定位全部 `fitCamera` 到当前视图全部 Pin（单城时直接居中放大到 10 级）。动画受 `disableAnimations` 控制。

### 3.2 城市标记与聚合（`buildTravelCityMarks` 纯函数）
- **坐标来源**：`lib/utils/china_cities.dart` 内置常用城市坐标表（`findChinaCity(name, preferProvince:)`，同步数据，无需额外资源）；若行程自带合法 `lat/lng`（中国范围内）则优先作为兜底。
- **同城合并**：key = `省|城市词干`；同城多条行程合并成一个 `TravelCityMark`（`trips`、`photos` 去重合并）。带 GPS 兜底的城市 key 为 `省|城市|gps`。
- **无坐标城市**：不在坐标表且无合法经纬度 → `unlocated`（key `?|省|城市`），**不生成地图 Pin / 不参与航线**，但 `all` 包含它，统计总数（省份数 / 城市数 / 进度环）仍由 `summarizeTrips` 按行程计算，不丢数、不崩溃；它们在抽屉城市清单中以未定位样式（`travel-city-unlocated-<key>`）展示，点击只打开城市故事、不移动地图。
- **聚合层**：`MarkerClusterLayerWidget`（`maxClusterRadius: 64`、`disableClusteringAtZoom: 9`、`zoomToBoundsOnClick: true`、`showPolygon: false`、`spiderfyCluster: false`）。聚合气泡 `_ClusterBubble` 为自定义 `Marker` widget（品牌渐变圆形 + 数量徽标，`travel-cluster-<count>`）；拉近到 9 级后散开为每个城市的圆形缩略照片 Pin（`_CityPin`：有照片取首张 `place_photo` 圆形头像；无图用暖色地标气泡）。
- **航线**：`PolylineLayer`（`travel-routes-layer`），按年份分组；每年内把已定位城市按出发日期升序排列，相邻同城去重，≥2 个不同坐标才成线；`StrokePattern.dashed(segments: [8, 6])` 柔虚线，按年份从 6 色盘中取色（78% 不透明度）。只有一个城市或无坐标的年份不画线。
- **Pin 点击**：`onMarkerTap` → 命中 `travel-marker-<key>` → `onCityTap(mark)` 先让相机 `move` 飞入该城，页面再展开 88% 城市故事。
- 测试用 Key 约定：`travel-flutter-map`、`travel-tile-layer-<style>`、`travel-cluster-layer`、`travel-routes-layer`、`travel-pin-<cityKey>`、`travel-cluster-<n>`。

## 4. 离线 / 降级

- **手动离线**：底图循环中的「离线」样式或 `TravelMapStyle.offline`：不挂 `TileLayer`，在地图上层 `Positioned.fill` 叠现有 `TravelMapView`（`ValueKey('travel-offline-map')`，原接口/实现不动），顶部显示「离线地图」提示条（`travel-offline-banner`，可点「重试在线底图」回到 Positron）。离线画布仍透传 `onAddTrip`（画布内的添加入口与「+ 点亮」/ FAB 共用 `showTravelEditor`），保留其原有接口与交互。
- **自动降级**：给 `TileLayer.errorTileCallback` 传入 `_onTileError`：**绝不 rethrow**；连续失败达到 `tileErrorThreshold`（默认 3）后 `postFrameCallback` 内置 `_tileFailed = true`，自动叠离线 `TravelMapView` 并显示「底图连不上，已切离线地图」提示条与「重试在线底图」（`travel-map-retry`）。`_retryOnline` 清零计数并回到在线底图；`_cycleStyle` 切样式也会重置失败计数。注意：抽屉全展开 88% 时提示条会被抽屉盖住，点把手回收到 16% 即可看到并重试（测试同路径）。
- 真实网络默认用 flutter_map 的 `NetworkTileProvider`，未开启 `silenceExceptions`，瓦片错误统一走 `errorTileCallback` → 降级。真机无网场景的 UI 逻辑由注入的失败 `TileProvider` 在 widget 测试中覆盖；真实联网在本机自动化里不做（测试不联网）。

## 5. 测试隔离（不联网）

- `TravelInteractiveMap` 公开参数：`state / trips / onCityTap / onAddTrip / knownProvinceShortNames / showQuickAdd / initialStyle / onStyleChanged / tileProvider / enableTileLayer / tileErrorThreshold / initialCenter / initialZoom / mapController / disableAnimations`；`TravelPage` 新增可选参数：`tileProvider`、`enableTileLayer`、`initialStyle`、`disableMapAnimations`（原 `TravelPage(state: ...)` 用法不变）。
- 当 `FLUTTER_TEST=true` 且未注入 `tileProvider` 时，**不挂在线 `TileLayer`**（只画底色 + 航线 + Pin），旧测试无需任何网络/平台通道准备。
- 新测试用 `_FakeTileProvider`（返回 1×1 透明 PNG 的 `MemoryImage`，记录请求次数）驱动真实 `TileLayer` 渲染路径；`_FailingTileProvider` 的 `offline` 开关模拟断网→恢复。`setUpAll` 里先 `rootBundle.loadString('assets/china_provinces.json')` 预热离线底图资产（离线画布用），城市坐标表是内嵌同步数据无需资源。
- flutter_map 8.4 默认 `NetworkTileProvider` 走 `path_provider` 缓存插件，在 widget 测试会 `MissingPluginException`，所以测试必须注入 provider 或保持 `FLUTTER_TEST` 隔离（已处理）。
- 离线画布 `TravelMapView` 自带持续的呼吸动画：测试里处于离线 / 降级状态时不要用 `pumpAndSettle`，改用固定次数 `pump(Duration)`（`tapHandle` helper 已统一为固定 pump）。

## 6. 旧测试 `travel_page_test.dart` 的最小适配

因 UI 结构调整（地图居中、抽屉三态、文案），仅做交互与断言层适配，17 个 v1.7 场景全部保留：
1. `wrap` 注入 `_FakeTileProvider()` 与 `disableMapAnimations: true`；新增 `expandSheet/tapHandle`（点 `travel-sheet-handle` 两次 16%→45%→88%）与年份菜单 helper（`openYearMenu / pickYear / closeYearMenu`）。
2. 概览断言改为读 `travel-sheet-summary-title`（「点亮 2 省 · 3 城」等）与 `travel-sheet-percent`（进度环百分比）；地图改为断言 `travel-flutter-map` / `travel-sheet` 存在，原 `travel-map-card` 仅在离线画布 `TravelMapView` 内出现。
3. 空态：筛选为空时不再整页空态，改断言地图 + 抽屉仍存在、`travel-fab` 不出现；家族完全无行程时断言空态按钮「点亮第一座城市」。
4. 滚动：原 `fling(ListView)` 改为取抽屉内 `ListView.controller!.jumpTo(0)`（向下 fling 会把 `DraggableScrollableSheet` 拖回收起态）。
5. 文案：`+ 点亮`、`点击城市图钉` 等新文案。
`trip_scope_v17_test.dart` 未改动、直接通过。

## 7. 验证结果

```
flutter analyze --no-pub lib/pages/travel_page.dart lib/widgets/travel_interactive_map.dart \
  lib/widgets/travel_map_view.dart test/travel_map_v18_test.dart test/travel_page_test.dart
→ 0 error / 0 warning；仅 7 条 info（SDK 3.47 对 package:flutter/material.dart 的弃用提示 ×5，
  以及 travel_page_test.dart 549–550 行原有用例里的 use_null_aware_elements ×2）
```

```
flutter test --no-pub test/travel_page_test.dart test/trip_scope_v17_test.dart test/travel_map_v18_test.dart
→ 00:09 +31: All tests passed!   （17 + 6 + 8）
flutter test --no-pub test/home_dashboard_model_test.dart test/scope_consistency_v17_test.dart test/travel_map_test.dart
→ 00:02 +59: All tests passed!   （其它引用 TravelMapView / 足迹的测试，回归通过）
```

新测试 `travel_map_v18_test.dart` 覆盖：
1. 真地图渲染：`FlutterMap` + CartoDB Positron `light_all` `TileLayer`（注入 provider 真实请求）+ 聚合层 + 航线层 + 三个悬浮控件；三段抽屉 16/45/88 的像素高度（672/440/96）；年份下拉切 2025 后统计/时间轴联动。
2. 底图样式循环：Positron → Dark Matter → 高德 → 离线（`TravelMapView`）→ Positron。
3. `TravelInteractiveMap` + `MapController` 定位全部（单城 → 居中杭州 `30.27, 120.15`，`zoom 10`）。
4. 点击 `travel-pin-浙江|杭州` → 抽屉 88% + `travel-city-story` 展示杭州故事 + 相机居中杭州 + 返回时间轴。
5. 瓦片连续失败自动降级 `TravelMapView` 不抛异常、抽屉/控件可用；回收把手后点「重试在线底图」回到在线瓦片层。
6. 无坐标城市「火星基地」：统计仍为「点亮 1 省 · 2 城」，不上地图 Pin，城市清单未定位条目可点开故事。
7. `buildTravelCityMarks`：阿坝未收录 → 归 `unlocated`、总数 3 不丢；成都/杭州按出发时间成 2026 航线；同城多行程合并单 Pin 不成线；无坐标/缺年份数据不崩。

## 8. 已知限制与后续可选改进

- **坐标表覆盖**：沿用 `china_cities.dart` 的常用城市表；如「阿坝」这类未收录的自治州/县级地名会进 `unlocated`（不丢统计、清单可见，但不上图）。若要更全覆盖，可在 `china_cities.dart` 或独立资源补充坐标（超出本任务独占 scope，未改）。
- **航线近似**：航线按「同年 → 已去重已定位城市 → 出发日期升序」直连，属于示意航线，不代表真实交通路径；无坐标城市不连线。
- **真机联网验证**：本环境以注入 provider 的单测验证逻辑，未在真机跑在线瓦片下载；如真机某网络下瓦片回调不触发，可把降级阈值 `tileErrorThreshold` 调小或改为超时降级。
- **全展开遮住顶部提示条**：离线提示条在全展开时被抽屉覆盖，需要回收抽屉后重试（与底部抽屉的标准层叠一致）。
