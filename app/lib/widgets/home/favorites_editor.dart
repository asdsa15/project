import 'package:flutter/material.dart';

import '../../utils/home_favorite_tools.dart';

typedef FavoriteLayout = ({List<String> keys, bool oneRow});

class FavoritesEditor extends StatefulWidget {
  const FavoritesEditor({
    super.key,
    required this.initial,
    required this.options,
    required this.defaults,
  });
  final FavoriteLayout initial;
  final List<String> options, defaults;
  @override
  State<FavoritesEditor> createState() => _FavoritesEditorState();
}

class _FavoritesEditorState extends State<FavoritesEditor> {
  late final items = [...widget.initial.keys];
  late bool compact = widget.initial.oneRow;
  String? replace;
  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final available = widget.options.where((k) => !items.contains(k));
    return SafeArea(
      child: FractionallySizedBox(
        heightFactor: .86,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Column(
            children: [
              Row(
                children: [
                  TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
                  Expanded(
                    child: Text(
                      '编辑常用',
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(context, (keys: items, oneRow: compact)),
                    child: const Text('保存'),
                  ),
                ],
              ),
              Row(
                children: [
                  Text('已选 ${items.length}/$kHomeFavoriteMax'),
                  const Spacer(),
                  const Text('只显示首行'),
                  Switch(value: compact, onChanged: (v) => setState(() => compact = v)),
                ],
              ),
              Expanded(
                child: ListView(
                  children: [
                    Text('拖动右侧手柄排序，点名称可替换。至少保留一项。', style: Theme.of(context).textTheme.bodySmall),
                    ReorderableListView.builder(
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      buildDefaultDragHandles: false,
                      itemCount: items.length,
                      onReorder: (a, b) => setState(() {
                        if (b > a) b--;
                        items.insert(b, items.removeAt(a));
                      }),
                      itemBuilder: (_, i) {
                        final k = items[i];
                        return Material(
                          key: ValueKey(k),
                          color: replace == k ? cs.primaryContainer : cs.surface,
                          child: ListTile(
                            dense: true,
                            contentPadding: EdgeInsets.zero,
                            leading: IconButton(
                              tooltip: '移除${homeFavoriteLabel(k)}',
                              icon: const Icon(Icons.remove_circle_outline),
                              onPressed: items.length == 1
                                  ? null
                                  : () => setState(() {
                                      items.removeAt(i);
                                      replace = null;
                                    }),
                            ),
                            title: Text(homeFavoriteLabel(k)),
                            subtitle: compact && i >= 4 ? const Text('双行时显示') : null,
                            onTap: () => setState(() => replace = replace == k ? null : k),
                            trailing: ReorderableDragStartListener(
                              index: i,
                              child: const SizedBox.square(
                                dimension: 48,
                                child: Icon(Icons.drag_handle),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                    const SizedBox(height: 12),
                    Text(
                      replace != null
                          ? '替换「${homeFavoriteLabel(replace!)}」'
                          : items.length >= kHomeFavoriteMax
                          ? '已满，先选择上方要替换的入口'
                          : '点选添加',
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                    Wrap(
                      spacing: 6,
                      children: [
                        for (final k in available)
                          ActionChip(
                            label: Text(homeFavoriteLabel(k)),
                            onPressed: replace == null && items.length >= kHomeFavoriteMax
                                ? null
                                : () => setState(() {
                                    if (replace == null) {
                                      items.add(k);
                                    } else {
                                      items[items.indexOf(replace!)] = k;
                                      replace = null;
                                    }
                                  }),
                          ),
                      ],
                    ),
                    TextButton(
                      onPressed: () => setState(() {
                        items
                          ..clear()
                          ..addAll(widget.defaults);
                        replace = null;
                        compact = false;
                      }),
                      child: const Text('恢复默认'),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
