// 旅行回忆弹层（v1.7 / 契约 4.4）。
//
// 展示某条行程的回忆列表（state.tripMemories 中 trip_id 匹配、未软删，created_at 倒序）
// + 添加回忆（文字必填或已上传图片；图片沿用编辑器同一套 ImagePicker + client.uploadImage）
// + 删除自己的回忆（state.deleteItem('trip-memories', id)）。
// 添加走 state.upsertLocalResource('trip-memories', {...})；仅父行程对我可见时才会被打开。

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:uuid/uuid.dart';

import '../services/api_client.dart';
import '../services/app_state.dart';
import '../theme/tokens.dart';
import '../utils/trip_scope.dart';
import 'place_photo.dart';
import 'trip_editor_sheet.dart' show tripDisplayTitle;

const Uuid _uuid = Uuid();

/// 打开某条行程的「旅行回忆」弹层。
Future<void> showTripMemoriesSheet(
  BuildContext context,
  AppState state, {
  required Map<String, dynamic> trip,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (ctx) {
      final media = MediaQuery.of(ctx);
      return Padding(
        padding: EdgeInsets.only(bottom: media.viewInsets.bottom),
        child: SizedBox(
          height: media.size.height * 0.78,
          child: TripMemoriesSheet(state: state, trip: trip),
        ),
      );
    },
  );
}

class TripMemoriesSheet extends StatefulWidget {
  const TripMemoriesSheet({super.key, required this.state, required this.trip});

  final AppState state;
  final Map<String, dynamic> trip;

  @override
  State<TripMemoriesSheet> createState() => _TripMemoriesSheetState();
}

class _TripMemoriesSheetState extends State<TripMemoriesSheet> {
  final _contentCtrl = TextEditingController();
  final _picker = ImagePicker();
  String _imageUrl = '';
  bool _uploading = false;
  bool _saving = false;

  String get _tripId => (widget.trip['id'] ?? '').toString();

  String? get _myId {
    final id = (widget.state.currentMember?['id'] ?? '').toString().trim();
    return id.isEmpty ? null : id;
  }

  @override
  void initState() {
    super.initState();
    widget.state.addListener(_onState);
  }

  @override
  void dispose() {
    widget.state.removeListener(_onState);
    _contentCtrl.dispose();
    super.dispose();
  }

  void _onState() {
    if (mounted) setState(() {});
  }

  void _snack(String msg) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(content: Text(msg), duration: const Duration(seconds: 2)));
  }

  String _authorName(String ownerId) {
    if (ownerId.isEmpty) return '家人';
    if (ownerId == _myId) return '我';
    for (final m in widget.state.familyMembers) {
      if ((m['id'] ?? '').toString() == ownerId) return memberDisplayName(m, fallback: '家人');
    }
    return '家人';
  }

  String _formatTime(dynamic raw) {
    final s = (raw ?? '').toString().trim();
    if (s.isEmpty) return '';
    if (s.length >= 16 && s[10] == 'T') return '${s.substring(0, 10)} ${s.substring(11, 16)}';
    return s;
  }

  Future<void> _pickImage() async {
    if (_uploading || _saving) return;
    FocusScope.of(context).unfocus();
    final source = await showModalBottomSheet<ImageSource>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: const Text('从相册选择'),
              onTap: () => Navigator.of(ctx).pop(ImageSource.gallery),
            ),
            ListTile(
              leading: const Icon(Icons.photo_camera_outlined),
              title: const Text('拍照'),
              onTap: () => Navigator.of(ctx).pop(ImageSource.camera),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (source == null || !mounted) return;
    XFile? file;
    try {
      file = await _picker.pickImage(source: source, maxWidth: 1080, maxHeight: 1080, imageQuality: 72);
    } catch (_) {
      if (mounted) _snack('打开相册/相机失败：请检查应用权限后重试');
      return;
    }
    if (file == null || !mounted) return;
    setState(() => _uploading = true);
    try {
      final bytes = await file.readAsBytes();
      if (bytes.isEmpty) throw '图片内容为空';
      final uploaded = await widget.state.client.uploadImage(base64Encode(bytes), mime: 'image/jpeg');
      final url = (uploaded['url'] ?? '').toString().trim();
      if (url.isEmpty) throw '服务端未返回图片地址';
      if (!mounted) return;
      setState(() => _imageUrl = url);
      _snack('图片已上传');
    } catch (e) {
      if (mounted) _snack('图片上传失败：$e');
    } finally {
      if (mounted) setState(() => _uploading = false);
    }
  }

  Future<void> _submit() async {
    if (_saving || _uploading) return;
    final content = _contentCtrl.text.trim();
    final imageUrl = _imageUrl.trim();
    if (content.isEmpty && imageUrl.isEmpty) {
      _snack('写点文字或添加一张照片再发布');
      return;
    }
    setState(() => _saving = true);
    final row = <String, dynamic>{
      'id': _uuid.v4(),
      'trip_id': _tripId,
      'content': content,
      'image_url': imageUrl,
      if (_myId != null) 'owner_id': _myId,
      'created_at': DateTime.now().toIso8601String(),
    };
    try {
      await widget.state.upsertLocalResource('trip-memories', row);
      if (!mounted) return;
      _contentCtrl.clear();
      setState(() {
        _imageUrl = '';
        _saving = false;
      });
      _snack('回忆已发布');
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      _snack('发布失败：$e');
    }
  }

  Future<void> _deleteMemory(Map<String, dynamic> memory) async {
    final id = (memory['id'] ?? '').toString();
    if (id.isEmpty) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除这段回忆？'),
        content: const Text('删除后家人将不再看到它。'),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
          FilledButton(
            key: const ValueKey('travel-memory-delete-confirm'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      await widget.state.deleteItem('trip-memories', id);
      if (mounted) _snack('回忆已删除');
    } catch (e) {
      if (mounted) _snack('删除失败：$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final client = widget.state.client;
    final myId = _myId;
    final memories = visibleTripMemories(widget.state.tripMemories, tripId: _tripId);
    final title = tripDisplayTitle(widget.trip);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(kGapPage + 4, 0, kGapItem, 4),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '旅行回忆',
                      style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: cs.onSurface),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
              IconButton(
                key: const ValueKey('travel-memories-close'),
                tooltip: '关闭',
                onPressed: () => Navigator.of(context).maybePop(),
                icon: const Icon(Icons.close),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: memories.isEmpty
              ? Center(
                  key: const ValueKey('travel-memories-empty'),
                  child: Padding(
                    padding: const EdgeInsets.all(kGapPage),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.auto_stories_outlined, size: 36, color: cs.outline),
                        const SizedBox(height: 8),
                        Text(
                          '还没有回忆，写下第一段吧',
                          style: TextStyle(fontSize: 13.5, color: cs.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                )
              : ListView.separated(
                  key: const ValueKey('travel-memories-list'),
                  padding: const EdgeInsets.fromLTRB(kGapPage + 4, kGapItem, kGapPage + 4, kGapItem),
                  itemCount: memories.length,
                  separatorBuilder: (_, _) => const SizedBox(height: kGapItem),
                  itemBuilder: (_, i) => _buildMemoryCard(context, memories[i], myId, client),
                ),
        ),
        const Divider(height: 1),
        Padding(
          padding: const EdgeInsets.fromLTRB(kGapPage + 4, kGapItem, kGapPage + 4, kGapItem),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_imageUrl.isNotEmpty) ...[
                Row(
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: SizedBox(
                        width: 56,
                        height: 56,
                        child: PlaceImage(url: _imageUrl, client: client, fit: BoxFit.cover),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text('已添加 1 张图片', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                    IconButton(
                      key: const ValueKey('travel-memory-remove-image'),
                      tooltip: '移除图片',
                      onPressed: _saving ? null : () => setState(() => _imageUrl = ''),
                      icon: const Icon(Icons.close, size: 18),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
              ],
              TextField(
                key: const ValueKey('travel-memory-input'),
                controller: _contentCtrl,
                enabled: !_saving,
                minLines: 1,
                maxLines: 3,
                maxLength: 300,
                style: const TextStyle(fontSize: 14),
                decoration: InputDecoration(
                  hintText: '写下这段旅程的回忆…',
                  counterText: '',
                  isDense: true,
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(kRadiusControl)),
                ),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  OutlinedButton.icon(
                    key: const ValueKey('travel-memory-add-image'),
                    onPressed: _uploading || _saving ? null : _pickImage,
                    icon: _uploading
                        ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.add_photo_alternate_outlined, size: 18),
                    label: Text(_uploading ? '上传中…' : '图片'),
                  ),
                  const Spacer(),
                  FilledButton(
                    key: const ValueKey('travel-memory-save'),
                    onPressed: _saving || _uploading ? null : _submit,
                    child: Text(_saving ? '发布中…' : '发布回忆'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildMemoryCard(
    BuildContext context,
    Map<String, dynamic> memory,
    String? myId,
    LifeOsApiClient client,
  ) {
    final cs = Theme.of(context).colorScheme;
    final id = (memory['id'] ?? '').toString();
    final ownerId = (memory['owner_id'] ?? '').toString().trim();
    final content = (memory['content'] ?? '').toString().trim();
    final imageUrl = (memory['image_url'] ?? '').toString().trim();
    final time = _formatTime(memory['created_at']);
    final mine = myId != null && ownerId == myId;

    return Container(
      key: ValueKey('travel-memory-$id'),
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
            children: [
              Icon(Icons.auto_stories_outlined, size: 14, color: cs.primary),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  time.isEmpty ? _authorName(ownerId) : '${_authorName(ownerId)} · $time',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
                ),
              ),
              if (mine)
                IconButton(
                  key: ValueKey('travel-memory-delete-$id'),
                  tooltip: '删除回忆',
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
                  onPressed: () => _deleteMemory(memory),
                  icon: Icon(Icons.delete_outline, size: 18, color: cs.onSurfaceVariant),
                ),
            ],
          ),
          if (imageUrl.isNotEmpty) ...[
            const SizedBox(height: 6),
            ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: PlaceImage(url: imageUrl, client: client, fit: BoxFit.cover, height: 160, width: double.infinity),
            ),
          ],
          if (content.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              content,
              style: TextStyle(fontSize: 13.5, height: 1.45, color: cs.onSurface),
            ),
          ],
        ],
      ),
    );
  }
}
