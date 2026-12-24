// 足迹「相册回填」弹层：选原图 → 本地解析 EXIF GPS/拍摄时间 → 按城市与
// 日期聚类成行程草稿 → 用户勾选确认后逐段建行程，并把照片（压缩后）
// 作为旅行回忆挂到对应行程。
//
// 约定：
// - 选图不传 maxWidth/quality，避免插件重编码抹掉 EXIF；逐张只读文件头
//   256KB 解析，不把全部原图读进内存。
// - 定位只在本机解析，不上传原图定位；上传的只是压缩后的回忆照片。
// - AppState.addTrip 返回新行程 id（Future<String>，协调者同步改造）。
// - 颜色只用 Theme colorScheme，跟随主题模板与深浅色。

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:image_picker/image_picker.dart';
import 'package:uuid/uuid.dart';

import '../services/app_state.dart';
import '../services/native_bridge.dart';
import '../theme/tokens.dart';
import '../utils/album_backfill.dart';
import '../utils/china_cities.dart';
import '../utils/photo_exif.dart';

const Uuid _uuid = Uuid();

/// 每段行程最多上传的回忆照片数。
const int _kMaxMemoryPhotosPerTrip = 9;

/// 打开相册回填弹层。返回成功创建的行程数；用户取消返回 null。
Future<int?> showTravelAlbumBackfill(BuildContext context, AppState state) {
  return showModalBottomSheet<int>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (ctx) {
      final media = MediaQuery.of(ctx);
      return Padding(
        padding: EdgeInsets.only(bottom: media.viewInsets.bottom),
        child: SizedBox(
          height: media.size.height * 0.88,
          child: TravelAlbumBackfillSheet(state: state),
        ),
      );
    },
  );
}

class TravelAlbumBackfillSheet extends StatefulWidget {
  const TravelAlbumBackfillSheet({super.key, required this.state});

  final AppState state;

  @override
  State<TravelAlbumBackfillSheet> createState() =>
      _TravelAlbumBackfillSheetState();
}

class _TravelAlbumBackfillSheetState extends State<TravelAlbumBackfillSheet> {
  final _picker = ImagePicker();
  final List<BackfillPhotoInput> _photos = [];
  List<BackfillDraft> _drafts = const [];

  /// 未勾选的草稿 key（默认全选，新出现的草稿自动勾选）。
  final Set<String> _deselected = {};
  bool _picking = false;
  bool _confirming = false;
  String? _statusText;

  String _draftKey(BackfillDraft draft) =>
      '${draft.province}|${draft.cityName}|'
      '${_formatDate(draft.startDate)}|${_formatDate(draft.endDate)}|'
      '${draft.overseas}';

  bool _isSelected(BackfillDraft draft) =>
      !_deselected.contains(_draftKey(draft));

  List<BackfillDraft> get _selectedDrafts =>
      _drafts.where(_isSelected).toList();

  /// 无 GPS 且还没手动选城市的照片（在 _photos 中的下标）。
  List<int> get _unrecognizedIndexes => [
    for (var i = 0; i < _photos.length; i++)
      if (!_photos[i].exif.hasGps && !_photos[i].hasManualCity) i,
  ];

  String? get _myId {
    final id = (widget.state.currentMember?['id'] ?? '').toString().trim();
    return id.isEmpty ? null : id;
  }

  void _refreshDrafts() {
    _drafts = clusterBackfillDrafts(_photos);
  }

  void _snack(String msg) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(seconds: 3)),
    );
  }

  Future<void> _pickPhotos() async {
    if (_picking || _confirming) return;
    FocusScope.of(context).unfocus();
    // Android 10+ 选原图前申请 ACCESS_MEDIA_LOCATION，防止系统剥离 EXIF GPS 坐标
    await NativeBridge.requestMediaLocationPermission();
    List<XFile> files;
    try {
      // 不传 maxWidth / imageQuality：保留原图与 EXIF 定位
      files = await _picker.pickMultiImage();
    } catch (_) {
      if (mounted) _snack('打开相册失败：请检查应用权限后重试');
      return;
    }
    if (files.isEmpty || !mounted) return;
    setState(() {
      _picking = true;
      _statusText = '正在解析照片定位…';
    });
    final knownPaths = _photos.map((p) => p.path).toSet();
    var added = 0;
    for (final file in files) {
      if (knownPaths.contains(file.path)) continue;
      final exif = await _readExifHead(file.path);
      _photos.add(BackfillPhotoInput(path: file.path, exif: exif));
      knownPaths.add(file.path);
      added++;
    }
    if (!mounted) return;
    setState(() {
      _picking = false;
      _statusText = null;
      _refreshDrafts();
    });
    if (added == 0) _snack('这些照片已经选过了');
  }

  /// 只读文件头 256KB 解析 EXIF，禁止整张原图进内存。
  Future<PhotoExif> _readExifHead(String path) async {
    try {
      final builder = BytesBuilder(copy: false);
      await for (final chunk in File(path).openRead(0, 256 * 1024)) {
        builder.add(chunk);
      }
      return parsePhotoExif(builder.takeBytes());
    } catch (_) {
      return const PhotoExif();
    }
  }

  void _assignManualCity(int photoIndex, LocatedCity located) {
    setState(() {
      _photos[photoIndex].manualCityName = located.city.name;
      _photos[photoIndex].manualProvince = located.province;
      _refreshDrafts();
    });
  }

  Future<void> _confirm() async {
    final selected = _selectedDrafts;
    if (selected.isEmpty || _confirming || _picking) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _confirming = true;
      _statusText = '正在点亮足迹…';
    });

    var tripOk = 0;
    var tripFail = 0;
    var photoOk = 0;
    var photoFail = 0;

    for (final draft in selected) {
      String tripId;
      try {
        tripId = await widget.state.addTrip(
          cityName: draft.cityName,
          province: draft.province,
          startDate: _formatDate(draft.startDate),
          endDate: _formatDate(draft.endDate),
          notes: '相册回填',
          lat: draft.lat,
          lng: draft.lng,
        );
      } catch (_) {
        tripFail++;
        continue;
      }
      tripOk++;
      // 照片挂为旅行回忆；单张失败不阻断行程创建与后续照片
      for (final photo in draft.photos.take(_kMaxMemoryPhotosPerTrip)) {
        try {
          await _uploadMemoryPhoto(tripId, photo.path);
          photoOk++;
        } catch (_) {
          photoFail++;
        }
      }
    }

    if (!mounted) return;
    setState(() {
      _confirming = false;
      _statusText = null;
    });

    final summary = StringBuffer('成功点亮 $tripOk 段行程');
    if (tripFail > 0) summary.write('，$tripFail 段失败');
    summary.write('；回忆照片上传成功 $photoOk 张');
    if (photoFail > 0) summary.write('，失败 $photoFail 张');
    summary.write('。');

    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('相册回填完成'),
        content: Text(summary.toString()),
        actions: [
          FilledButton(
            key: const ValueKey('travel-album-summary-ok'),
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    // 有行程建成即关闭（避免重复确认造成重复行程）；全部失败则留在
    // 弹层里让用户重试。
    if (tripOk > 0) Navigator.of(context).pop(tripOk);
  }

  Future<void> _uploadMemoryPhoto(String tripId, String path) async {
    Uint8List? compressed;
    try {
      compressed = await FlutterImageCompress.compressWithFile(
        path,
        minWidth: 1080,
        minHeight: 1080,
        quality: 72,
        format: CompressFormat.jpeg,
      );
    } catch (_) {
      compressed = null;
    }
    var bytes = compressed;
    if (bytes == null || bytes.isEmpty) {
      // 压缩不可用时，仅对体积不大的常见格式退回原图上传
      final file = File(path);
      final lower = path.toLowerCase();
      final isCommon =
          lower.endsWith('.jpg') ||
          lower.endsWith('.jpeg') ||
          lower.endsWith('.png');
      if (!isCommon || await file.length() > 3 * 1024 * 1024) {
        throw StateError('照片压缩失败');
      }
      bytes = await file.readAsBytes();
    }
    final uploaded = await widget.state.client.uploadImage(
      base64Encode(bytes),
      mime: 'image/jpeg',
    );
    final url = (uploaded['url'] ?? '').toString().trim();
    if (url.isEmpty) throw StateError('服务端未返回图片地址');
    await widget.state.upsertLocalResource('trip-memories', <String, dynamic>{
      'id': _uuid.v4(),
      'trip_id': tripId,
      'content': '相册回填',
      'image_url': url,
      if (_myId != null) 'owner_id': _myId,
      'created_at': DateTime.now().toIso8601String(),
    });
  }

  String _formatDate(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-'
      '${d.month.toString().padLeft(2, '0')}-'
      '${d.day.toString().padLeft(2, '0')}';

  String _draftDateLabel(BackfillDraft draft) {
    if (draft.dateUnknown) return '拍摄日期未知，暂按今天';
    final start = _formatDate(draft.startDate);
    final end = _formatDate(draft.endDate);
    return start == end ? start : '$start – $end';
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final unrecognized = _unrecognizedIndexes;
    final busy = _picking || _confirming;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(kGapPage + 4, 0, kGapItem, 4),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  '相册回填足迹',
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w800,
                    color: cs.onSurface,
                  ),
                ),
              ),
              IconButton(
                key: const ValueKey('travel-album-close'),
                tooltip: '关闭',
                onPressed: busy ? null : () => Navigator.of(context).maybePop(),
                icon: const Icon(Icons.close),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: ListView(
            key: const ValueKey('travel-album-list'),
            padding: const EdgeInsets.fromLTRB(
              kGapPage + 4,
              kGapItem,
              kGapPage + 4,
              kGapItem,
            ),
            children: [
              _buildIntro(context),
              if (_photos.isNotEmpty) ...[
                const SizedBox(height: kGapItem),
                Text(
                  '已选 ${_photos.length} 张 · 识别出 ${_drafts.length} 段行程'
                  '${unrecognized.isEmpty ? '' : ' · ${unrecognized.length} 张未识别到定位'}',
                  style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
                ),
              ],
              if (_drafts.isNotEmpty) ...[
                const SizedBox(height: kGapItem),
                for (final draft in _drafts) ...[
                  _buildDraftCard(context, draft),
                  const SizedBox(height: kGapItem),
                ],
              ],
              if (unrecognized.isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(
                  '未识别到定位（${unrecognized.length}）',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: cs.onSurface,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '这些照片没有定位信息（或定位已被抹掉）。手动选一个城市，'
                  '就会并入上面的行程草稿。',
                  style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
                ),
                const SizedBox(height: kGapItem),
                for (final index in unrecognized) ...[
                  _buildUnrecognizedRow(context, index),
                  const SizedBox(height: kGapItem),
                ],
              ],
              if (_photos.isEmpty) _buildEmptyHint(context),
            ],
          ),
        ),
        const Divider(height: 1),
        Padding(
          padding: const EdgeInsets.fromLTRB(
            kGapPage + 4,
            kGapItem,
            kGapPage + 4,
            kGapItem,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_statusText != null) ...[
                Row(
                  children: [
                    const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      _statusText!,
                      style: TextStyle(
                        fontSize: 12.5,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: kGapItem),
              ],
              Row(
                children: [
                  OutlinedButton.icon(
                    key: const ValueKey('travel-album-pick'),
                    onPressed: busy ? null : _pickPhotos,
                    icon: const Icon(Icons.photo_library_outlined, size: 18),
                    label: Text(_photos.isEmpty ? '选择照片' : '继续添加'),
                  ),
                  const Spacer(),
                  FilledButton(
                    key: const ValueKey('travel-album-confirm'),
                    onPressed: busy || _selectedDrafts.isEmpty
                        ? null
                        : _confirm,
                    child: Text(
                      _selectedDrafts.isEmpty
                          ? '确认点亮'
                          : '确认点亮（${_selectedDrafts.length} 段）',
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildIntro(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(kGapCard),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(kRadiusCard),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.6)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.my_location_outlined, size: 18, color: cs.primary),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '照片定位只在本机解析，不会上传原图定位信息。'
              '请尽量选相机原图：微信转发、截图等图片的定位常被抹掉，'
              '这类照片需要手动选城市。',
              style: TextStyle(
                fontSize: 12.5,
                height: 1.45,
                color: cs.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyHint(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 36),
      child: Column(
        children: [
          Icon(Icons.photo_album_outlined, size: 36, color: cs.outline),
          const SizedBox(height: 8),
          Text(
            '选几张旅行照片，自动识别去过的城市和日期',
            style: TextStyle(fontSize: 13.5, color: cs.onSurfaceVariant),
          ),
        ],
      ),
    );
  }

  Widget _buildDraftCard(BuildContext context, BackfillDraft draft) {
    final cs = Theme.of(context).colorScheme;
    final selected = _isSelected(draft);
    final title = draft.province.isEmpty
        ? draft.cityName
        : '${draft.cityName} · ${draft.province}';
    return Container(
      key: ValueKey('travel-album-draft-${_draftKey(draft)}'),
      padding: const EdgeInsets.all(kGapCard),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(kRadiusCard),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.6)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Checkbox(
                value: selected,
                visualDensity: VisualDensity.compact,
                onChanged: _confirming
                    ? null
                    : (value) {
                        setState(() {
                          if (value == true) {
                            _deselected.remove(_draftKey(draft));
                          } else {
                            _deselected.add(_draftKey(draft));
                          }
                        });
                      },
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                              color: cs.onSurface,
                            ),
                          ),
                        ),
                        if (draft.overseas) ...[
                          const SizedBox(width: 6),
                          _buildChip(context, '境外定位'),
                        ],
                        if (draft.dateUnknown) ...[
                          const SizedBox(width: 6),
                          _buildChip(context, '日期未知'),
                        ],
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${_draftDateLabel(draft)} · ${draft.photos.length} 张照片',
                      style: TextStyle(
                        fontSize: 12.5,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: kGapItem),
          _buildThumbStrip(context, draft.photos),
        ],
      ),
    );
  }

  Widget _buildChip(BuildContext context, String label) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: cs.secondaryContainer,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: TextStyle(fontSize: 11, color: cs.onSecondaryContainer),
      ),
    );
  }

  Widget _buildThumbStrip(
    BuildContext context,
    List<BackfillPhotoInput> photos,
  ) {
    final cs = Theme.of(context).colorScheme;
    const shown = 9;
    return SizedBox(
      height: 56,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: photos.length > shown ? shown + 1 : photos.length,
        separatorBuilder: (_, _) => const SizedBox(width: 6),
        itemBuilder: (_, i) {
          if (i >= shown) {
            return Container(
              width: 56,
              height: 56,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: cs.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(
                '+${photos.length - shown}',
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
            );
          }
          return _buildThumb(context, photos[i].path, size: 56);
        },
      ),
    );
  }

  Widget _buildThumb(
    BuildContext context,
    String path, {
    required double size,
  }) {
    final cs = Theme.of(context).colorScheme;
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: Image.file(
        File(path),
        width: size,
        height: size,
        cacheWidth: 160,
        fit: BoxFit.cover,
        errorBuilder: (_, _, _) => Container(
          width: size,
          height: size,
          alignment: Alignment.center,
          color: cs.surfaceContainerHighest,
          child: Icon(Icons.broken_image_outlined, color: cs.outline),
        ),
      ),
    );
  }

  Widget _buildUnrecognizedRow(BuildContext context, int photoIndex) {
    final cs = Theme.of(context).colorScheme;
    final photo = _photos[photoIndex];
    final takenAt = photo.exif.takenAt;
    return Container(
      key: ValueKey('travel-album-unrecognized-$photoIndex'),
      padding: const EdgeInsets.all(kGapCard),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(kRadiusCard),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.6)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _buildThumb(context, photo.path, size: 56),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  takenAt == null
                      ? '未识别到定位 · 拍摄日期未知'
                      : '未识别到定位 · ${_formatDate(takenAt)}',
                  style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
                ),
                const SizedBox(height: 6),
                Autocomplete<LocatedCity>(
                  key: ValueKey('travel-album-manual-city-$photoIndex'),
                  displayStringForOption: (option) =>
                      '${option.city.name} · ${option.province}',
                  optionsBuilder: (textEditingValue) {
                    final query = textEditingValue.text.trim();
                    if (query.isEmpty)
                      return const Iterable<LocatedCity>.empty();
                    return allChinaCities
                        .where(
                          (item) =>
                              item.city.name.contains(query) ||
                              item.province.contains(query),
                        )
                        .take(8);
                  },
                  onSelected: (option) => _assignManualCity(photoIndex, option),
                  fieldViewBuilder:
                      (context, controller, focusNode, onFieldSubmitted) {
                        return TextField(
                          controller: controller,
                          focusNode: focusNode,
                          enabled: !_confirming,
                          style: const TextStyle(fontSize: 14),
                          decoration: InputDecoration(
                            hintText: '手动选城市，如 成都',
                            isDense: true,
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(
                                kRadiusControl,
                              ),
                            ),
                          ),
                        );
                      },
                  optionsViewBuilder: (context, onSelected, options) {
                    return Align(
                      alignment: Alignment.topLeft,
                      child: Material(
                        elevation: 4,
                        borderRadius: BorderRadius.circular(kRadiusControl),
                        child: SizedBox(
                          width: 280,
                          child: ListView.builder(
                            padding: EdgeInsets.zero,
                            shrinkWrap: true,
                            itemCount: options.length,
                            itemBuilder: (_, i) {
                              final option = options.elementAt(i);
                              return ListTile(
                                dense: true,
                                title: Text(
                                  '${option.city.name} · ${option.province}',
                                ),
                                onTap: () => onSelected(option),
                              );
                            },
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
