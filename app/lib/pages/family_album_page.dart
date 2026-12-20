import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../services/app_state.dart';
import '../theme/tokens.dart';
import '../widgets/common/common.dart';

/// 选图结果：压缩后的图片字节与 MIME 类型（测试可注入假实现）。
class PickedAlbumImage {
  const PickedAlbumImage({required this.bytes, this.mime = 'image/jpeg'});

  final List<int> bytes;
  final String mime;
}

/// 家庭相册：全家共享的照片墙（上传 / 网格浏览 / 查看大图 / 删除）。
class FamilyAlbumPage extends StatefulWidget {
  const FamilyAlbumPage({super.key, required this.state, this.pickImage});

  final AppState state;

  /// 选图函数；默认用 [ImagePicker] 从相册选图，测试可注入。
  final Future<PickedAlbumImage?> Function()? pickImage;

  @override
  State<FamilyAlbumPage> createState() => _FamilyAlbumPageState();
}

class _FamilyAlbumPageState extends State<FamilyAlbumPage> {
  /// 与 `/api/uploads/photo` 的上限一致：5MB。
  static const int _maxPhotoBytes = 5 * 1024 * 1024;

  final ImagePicker _picker = ImagePicker();
  bool _uploading = false;

  Future<PickedAlbumImage?> _pickFromGallery() async {
    final file = await _picker.pickImage(
      source: ImageSource.gallery,
      maxWidth: 1600,
      maxHeight: 1600,
      imageQuality: 80,
    );
    if (file == null) return null;
    final bytes = await file.readAsBytes();
    return PickedAlbumImage(bytes: bytes, mime: 'image/jpeg');
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg)));
  }

  /// 可选说明对话框：返回 null 表示取消，返回字符串（可为空串）表示确认上传。
  Future<String?> _askCaption() {
    var caption = '';
    return showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('照片说明'),
        content: TextField(
          autofocus: true,
          maxLength: 100,
          maxLines: 2,
          textInputAction: TextInputAction.done,
          decoration: const InputDecoration(
            labelText: '给这张照片写一句说明（选填）',
            hintText: '例如：周末公园野餐',
          ),
          onChanged: (v) => caption = v,
          onSubmitted: (v) => Navigator.pop(ctx, v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, caption.trim()),
            child: const Text('上传'),
          ),
        ],
      ),
    );
  }

  Future<void> _pickAndAdd() async {
    if (_uploading) return;
    PickedAlbumImage? picked;
    try {
      picked = await (widget.pickImage ?? _pickFromGallery)();
    } catch (e) {
      _toast('选择图片失败：$e');
      return;
    }
    if (picked == null || !mounted) return;
    final bytes = picked.bytes;
    if (bytes.isEmpty) {
      _toast('图片无效，请换一张');
      return;
    }
    if (bytes.length > _maxPhotoBytes) {
      _toast('图片过大请换一张');
      return;
    }
    final caption = await _askCaption();
    if (caption == null || !mounted) return;
    setState(() => _uploading = true);
    try {
      final url = await widget.state.uploadFamilyPhoto(
        base64Encode(bytes),
        mime: picked.mime,
      );
      await widget.state.saveFamilyPhoto(
        photoUrl: url,
        caption: caption.isEmpty ? null : caption,
        takenAt: DateTime.now().toIso8601String(),
      );
      if (!mounted) return;
      _toast('已添加照片');
    } catch (e) {
      _toast('上传失败：$e');
    } finally {
      if (mounted) setState(() => _uploading = false);
    }
  }

  Future<void> _openPhoto(Map<String, dynamic> photo) async {
    final deleted = await showDialog<bool>(
      context: context,
      builder: (ctx) => _PhotoViewer(state: widget.state, photo: photo),
    );
    if (deleted == true && mounted) _toast('已删除照片');
  }

  /// 按拍摄时间（缺省用创建时间）倒序；软删行不展示。
  List<Map<String, dynamic>> _sortedPhotos(List<Map<String, dynamic>> source) {
    final list = [
      for (final p in source)
        if (p['deleted_at'] == null) p,
    ];
    DateTime key(Map<String, dynamic> p) {
      final raw = (p['taken_at'] ?? '').toString();
      final fallback = (p['created_at'] ?? '').toString();
      return DateTime.tryParse(raw) ??
          DateTime.tryParse(fallback) ??
          DateTime.fromMillisecondsSinceEpoch(0);
    }

    list.sort((a, b) {
      final byTime = key(b).compareTo(key(a));
      if (byTime != 0) return byTime;
      return (b['created_at'] ?? '').toString().compareTo(
        (a['created_at'] ?? '').toString(),
      );
    });
    return list;
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.state;
    return Scaffold(
      appBar: AppBar(
        title: const Text('家庭相册'),
        actions: [
          if (_uploading)
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 16),
              child: Center(
                child: SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            )
          else
            IconButton(
              tooltip: '添加照片',
              icon: const Icon(Icons.add_photo_alternate_outlined),
              onPressed: _pickAndAdd,
            ),
        ],
        bottom: _uploading
            ? const PreferredSize(
                preferredSize: Size.fromHeight(2),
                child: LinearProgressIndicator(minHeight: 2),
              )
            : null,
      ),
      body: ListenableBuilder(
        listenable: s,
        builder: (context, _) {
          final photos = _sortedPhotos(s.familyPhotos);
          if (photos.isEmpty) return _buildEmpty(context);
          return _buildGrid(context, photos);
        },
      ),
    );
  }

  Widget _buildEmpty(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: constraints.maxHeight),
          child: Center(
            child: AppEmptyState(
              icon: Icons.photo_library_outlined,
              title: '还没有家庭照片',
              message: '把家人的美好瞬间放进共享相册，全家都能看到',
              actionLabel: '添加第一张照片',
              onAction: _uploading ? null : _pickAndAdd,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildGrid(BuildContext context, List<Map<String, dynamic>> photos) {
    final cs = Theme.of(context).colorScheme;
    return LayoutBuilder(
      builder: (context, constraints) {
        final cols = constraints.maxWidth >= 600 ? 3 : 2;
        final tile =
            (constraints.maxWidth - kGapPage * 2 - kGapItem * (cols - 1)) /
            cols;
        return GridView.builder(
          padding: const EdgeInsets.fromLTRB(
            kGapPage,
            8,
            kGapPage,
            kGapPage + 72,
          ),
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: cols,
            mainAxisSpacing: kGapItem,
            crossAxisSpacing: kGapItem,
            mainAxisExtent: tile + 36,
          ),
          itemCount: photos.length,
          itemBuilder: (context, i) {
            final photo = photos[i];
            final id = (photo['id'] ?? '').toString();
            final caption = (photo['caption'] ?? '').toString().trim();
            return AppCard(
              key: ValueKey('family_photo_$id'),
              padding: EdgeInsets.zero,
              margin: EdgeInsets.zero,
              onTap: () => _openPhoto(photo),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  AspectRatio(
                    aspectRatio: 1,
                    child: _PhotoImage(
                      state: widget.state,
                      photo: photo,
                      fit: BoxFit.cover,
                    ),
                  ),
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: Text(
                          caption.isNotEmpty ? caption : '未填写说明',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            color: caption.isNotEmpty
                                ? cs.onSurface
                                : cs.onSurfaceVariant,
                            fontWeight: caption.isNotEmpty
                                ? FontWeight.w500
                                : FontWeight.w400,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }
}

/// 带鉴权头的网络图片：加载中 / 失败都有占位，不向外抛异常。
class _PhotoImage extends StatelessWidget {
  const _PhotoImage({
    required this.state,
    required this.photo,
    required this.fit,
  });

  final AppState state;
  final Map<String, dynamic> photo;
  final BoxFit fit;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final url = (photo['photo_url'] ?? '').toString();
    Widget placeholder({required bool failed}) => Container(
      color: cs.surfaceContainerHighest,
      alignment: Alignment.center,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            failed ? Icons.broken_image_outlined : Icons.photo_outlined,
            color: cs.onSurfaceVariant,
            size: 28,
          ),
          if (failed) ...[
            const SizedBox(height: 4),
            Text(
              '图片加载失败',
              style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
            ),
          ],
        ],
      ),
    );
    return Image.network(
      state.client.fullUrl(url),
      headers: state.client.authHeaders,
      fit: fit,
      width: double.infinity,
      height: double.infinity,
      frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
        if (wasSynchronouslyLoaded || frame != null) return child;
        return placeholder(failed: false);
      },
      errorBuilder: (context, error, stackTrace) => placeholder(failed: true),
    );
  }
}

String _formatPhotoDate(String? raw) {
  final text = (raw ?? '').trim();
  if (text.isEmpty) return '';
  final dt = DateTime.tryParse(text)?.toLocal();
  if (dt == null) return '';
  final date = '${dt.year}年${dt.month}月${dt.day}日';
  if (dt.hour == 0 && dt.minute == 0 && dt.second == 0) return date;
  final hh = dt.hour.toString().padLeft(2, '0');
  final mm = dt.minute.toString().padLeft(2, '0');
  return '$date $hh:$mm';
}

String? _ownerName(AppState state, String? ownerId) {
  if (ownerId == null || ownerId.isEmpty) return null;
  for (final m in state.familyMembers) {
    if (m['id']?.toString() == ownerId) {
      final name = (m['name'] ?? '').toString().trim();
      if (name.isNotEmpty) return name;
    }
  }
  if (state.currentMember?['id']?.toString() == ownerId) {
    final name = (state.currentMember?['name'] ?? '').toString().trim();
    if (name.isNotEmpty) return name;
  }
  return null;
}

/// 查看层：大图 + 说明 + 拍摄日期 + 上传者 + 删除（二次确认）。
class _PhotoViewer extends StatefulWidget {
  const _PhotoViewer({required this.state, required this.photo});

  final AppState state;
  final Map<String, dynamic> photo;

  @override
  State<_PhotoViewer> createState() => _PhotoViewerState();
}

class _PhotoViewerState extends State<_PhotoViewer> {
  bool _deleting = false;
  String? _error;

  Future<void> _confirmDelete() async {
    if (_deleting) return;
    final id = (widget.photo['id'] ?? '').toString();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除这张照片？'),
        content: const Text('删除后家人将看不到这张照片。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() {
      _deleting = true;
      _error = null;
    });
    try {
      await widget.state.deleteFamilyPhoto(id);
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _deleting = false;
        _error = '删除失败：$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final photo = widget.photo;
    final caption = (photo['caption'] ?? '').toString().trim();
    final dateText = _formatPhotoDate(photo['taken_at']?.toString());
    final ownerName = _ownerName(widget.state, photo['owner_id']?.toString());
    final screen = MediaQuery.sizeOf(context);
    final metaStyle = TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant);

    return Dialog(
      insetPadding: const EdgeInsets.all(kGapPage),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: 520,
          maxHeight: screen.height * 0.88,
        ),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(kGapPage),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Align(
                alignment: Alignment.centerRight,
                child: IconButton(
                  tooltip: '关闭',
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.close),
                  onPressed: _deleting
                      ? null
                      : () => Navigator.of(context).pop(false),
                ),
              ),
              ConstrainedBox(
                constraints: BoxConstraints(maxHeight: screen.height * 0.45),
                child: Center(
                  child: AspectRatio(
                    aspectRatio: 1,
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(kRadiusControl),
                      child: _PhotoImage(
                        state: widget.state,
                        photo: photo,
                        fit: BoxFit.contain,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: kGapCard),
              Text(
                caption.isNotEmpty ? caption : '这张照片没有填写说明',
                style: Theme.of(context).textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                  color: caption.isNotEmpty
                      ? cs.onSurface
                      : cs.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 6),
              if (dateText.isNotEmpty)
                Row(
                  children: [
                    Icon(Icons.schedule, size: 15, color: cs.onSurfaceVariant),
                    const SizedBox(width: 4),
                    Expanded(child: Text('拍摄于 $dateText', style: metaStyle)),
                  ],
                ),
              if (ownerName != null && ownerName.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Row(
                    children: [
                      Icon(
                        Icons.person_outline,
                        size: 15,
                        color: cs.onSurfaceVariant,
                      ),
                      const SizedBox(width: 4),
                      Expanded(
                        child: Text('由 $ownerName 分享', style: metaStyle),
                      ),
                    ],
                  ),
                ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(Icons.error_outline, size: 16, color: cs.error),
                      const SizedBox(width: 4),
                      Expanded(
                        child: Text(
                          _error!,
                          style: TextStyle(fontSize: 12.5, color: cs.error),
                        ),
                      ),
                    ],
                  ),
                ),
              const SizedBox(height: kGapCard),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: _deleting
                        ? null
                        : () => Navigator.of(context).pop(false),
                    child: const Text('关闭'),
                  ),
                  const SizedBox(width: kGapItem),
                  FilledButton.tonalIcon(
                    onPressed: _deleting ? null : _confirmDelete,
                    style: FilledButton.styleFrom(foregroundColor: cs.error),
                    icon: _deleting
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.delete_outline, size: 18),
                    label: const Text('删除照片'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
