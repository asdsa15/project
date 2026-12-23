// LifeOS v2.4 · M2 本地小说阅读书架与阅读器。
//
// 特点：
//  - 使用 Drift `LeisureDatabase` 按成员隔离保存书籍、阅读位置、编码偏好与书签；
//  - 移除书架条目默认不删除用户原始文件；
//  - 支持 UTF-8 / BOM / GBK 提示、自动章节索引、无章节按段回退、字号/行距/纸色/夜间主题、书签与书内搜索。
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:uuid/uuid.dart';
import 'package:file_picker/file_picker.dart';

import '../../services/leisure_files.dart';
import '../../services/leisure_remote_service.dart';

import '../../services/app_state.dart';
import '../../services/leisure_store.dart';
import '../../utils/txt_reader_engine.dart';

class ReaderLibraryPage extends StatefulWidget {
  const ReaderLibraryPage({
    super.key,
    required this.state,
    this.db,
    this.resumeId,
  });

  final AppState state;
  final LeisureDatabase? db;
  final String? resumeId;

  @override
  State<ReaderLibraryPage> createState() => _ReaderLibraryPageState();
}

class _ReaderLibraryPageState extends State<ReaderLibraryPage> {
  LeisureDatabase get _db => widget.db ?? LeisureDatabase.instance;
  String get _scope => leisureScopeOfMember(widget.state.currentMember);

  List<LeisureMediaItem> _books = const <LeisureMediaItem>[];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _lastScope = _scope;
    widget.state.addListener(_checkScope);
    _reload(resume: true);
  }

  late String _lastScope;
  void _checkScope() {
    if (_scope == _lastScope) return;
    _lastScope = _scope;
    setState(() => _books = []);
    final route = ModalRoute.of(context);
    if (route != null && route.isActive) {
      Navigator.of(context).popUntil((r) => r == route);
    }
    _reload();
  }

  @override
  void dispose() {
    widget.state.removeListener(_checkScope);
    super.dispose();
  }

  Future<void> _reload({bool resume = false}) async {
    final scope = _scope;
    final items = await _db.listItems(scope, mediaType: 'book');
    if (!mounted || scope != _scope) return;
    setState(() {
      _books = items;
      _loading = false;
    });
    if (resume && widget.resumeId != null) {
      for (final book in items) {
        if (book.id == widget.resumeId) {
          await _openBook(book);
          break;
        }
      }
    }
  }

  Future<void> _pickBook({LeisureMediaItem? relinkTarget}) async {
    final scope = _scope;
    try {
      final file = await FilePicker.pickFile(
        type: FileType.custom,
        allowedExtensions: ['txt'],
      );
      if (!mounted || file == null || scope != _scope) return;
      final item = await importMedia(
        file,
        scope,
        book: true,
        replace: relinkTarget,
      );
      try {
        await _db.upsertItem(item);
      } catch (_) {
        await removeMediaCopy(item);
        rethrow;
      }
      if (relinkTarget != null) await removeMediaCopy(relinkTarget);
      if (mounted && scope == _scope) await _reload();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('导入失败，请选择可读取的 TXT 并检查剩余空间')),
        );
      }
    }
  }

  Future<void> _openBook(LeisureMediaItem book) async {
    final exists = await File(book.uri).exists();
    if (!mounted || book.memberScope != _scope) return;
    if (!exists) {
      if (!mounted) return;
      final relink = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('文件已移动或无权限'),
          content: Text('找不到「${book.displayName}」的原文件：\n${book.uri}'),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('重新关联'),
            ),
          ],
        ),
      );
      if (relink == true) await _pickBook(relinkTarget: book);
      return;
    }
    if (!mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => _TxtReaderView(book: book, db: _db),
      ),
    );
    await _reload();
  }

  Future<void> _showOnlineBooksSheet() async {
    final remote = LeisureRemoteService(widget.state.client);
    final ctrl = TextEditingController();
    LeisureSearchResult<LeisureRemoteBook>? result;
    String? err;
    bool loading = true;
    bool booted = false;
    String? downloadingId;
    LeisureMediaItem? openAfter;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      useSafeArea: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          Future<void> runSearch() async {
            setModalState(() {
              loading = true;
              err = null;
            });
            try {
              final r = await remote.searchBooks(ctrl.text);
              if (ctx.mounted) {
                setModalState(() {
                  result = r;
                  loading = false;
                });
              }
            } catch (e) {
              if (ctx.mounted) {
                setModalState(() {
                  err = e.toString().replaceFirst('Exception: ', '');
                  loading = false;
                });
              }
            }
          }

          Future<void> downloadBook(LeisureRemoteBook b) async {
            if (downloadingId != null) return;
            final scope = _scope;
            setModalState(() => downloadingId = b.id);
            try {
              final content = await remote.fetchBookText(b.textUrl);
              final item = await importRemoteBookText(
                title: b.title,
                content: content,
                scope: scope,
              );
              try {
                await _db.upsertItem(item);
              } catch (_) {
                await removeMediaCopy(item);
                rethrow;
              }
              openAfter = item;
              if (ctx.mounted) Navigator.pop(ctx);
            } catch (e) {
              if (ctx.mounted) {
                setModalState(() {
                  downloadingId = null;
                  err = '下载失败：${e.toString().replaceFirst('Exception: ', '')}';
                });
              }
            }
          }

          if (!booted) {
            booted = true;
            unawaited(runSearch());
          }

          final cs = Theme.of(ctx).colorScheme;
          final items = result?.items ?? const <LeisureRemoteBook>[];
          return SizedBox(
            height: MediaQuery.of(ctx).size.height * 0.78,
            child: Padding(
              padding: EdgeInsets.fromLTRB(
                16,
                0,
                16,
                MediaQuery.of(ctx).viewInsets.bottom + 12,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      const Text(
                        '在线书源',
                        style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
                      ),
                      const SizedBox(width: 8),
                      if (result != null)
                        Expanded(
                          child: Text(
                            result!.label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: ctrl,
                    textInputAction: TextInputAction.search,
                    onSubmitted: (_) => runSearch(),
                    decoration: InputDecoration(
                      hintText: '搜索书名或作者（点选自动收入书架）',
                      isDense: true,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                      suffixIcon: IconButton(
                        tooltip: '搜索',
                        onPressed: loading ? null : runSearch,
                        icon: const Icon(Icons.search_rounded),
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Expanded(
                    child: loading
                        ? const Center(child: CircularProgressIndicator())
                        : err != null
                        ? Center(
                            child: Text(
                              err!,
                              style: TextStyle(fontSize: 13, color: cs.error),
                            ),
                          )
                        : items.isEmpty
                        ? Center(
                            child: Text(
                              '未找到匹配书籍，换个关键词试试',
                              style: TextStyle(color: cs.onSurfaceVariant),
                            ),
                          )
                        : ListView.separated(
                            itemCount: items.length,
                            separatorBuilder: (_, _) => const Divider(height: 1),
                            itemBuilder: (_, i) {
                              final b = items[i];
                              final busy = downloadingId == b.id;
                              return ListTile(
                                contentPadding: EdgeInsets.zero,
                                leading: Icon(Icons.menu_book_rounded, color: cs.primary),
                                title: Text(
                                  b.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                subtitle: Text(
                                  b.author,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 12),
                                ),
                                trailing: busy
                                    ? const SizedBox(
                                        width: 18,
                                        height: 18,
                                        child: CircularProgressIndicator(strokeWidth: 2),
                                      )
                                    : const Icon(Icons.download_outlined),
                                onTap: downloadingId == null
                                    ? () => downloadBook(b)
                                    : null,
                              );
                            },
                          ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
    ctrl.dispose();
    if (openAfter != null && mounted) {
      await _reload();
      if (mounted) await _openBook(openAfter!);
    }
  }

  Future<void> _removeBook(LeisureMediaItem book) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('移出书架？'),
        content: Text('将从书架移除「${book.displayName}」，不会删除手机里的原文件。'),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('移出'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    if (!mounted || book.memberScope != _scope) return;
    await _db.removeItem(book.memberScope, book.id);
    await removeMediaCopy(book);
    await _reload();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('本地阅读'),
        actions: <Widget>[
          IconButton(
            key: const ValueKey('reader_online_btn'),
            tooltip: '在线书源',
            onPressed: _showOnlineBooksSheet,
            icon: const Icon(Icons.cloud_outlined),
          ),
          IconButton(
            key: const ValueKey('reader_add_btn'),
            tooltip: '导入 TXT',
            onPressed: () => _pickBook(),
            icon: const Icon(Icons.note_add_outlined),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _books.isEmpty
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(28),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Icon(
                      Icons.menu_book_outlined,
                      size: 48,
                      color: cs.onSurfaceVariant,
                    ),
                    const SizedBox(height: 12),
                    const Text(
                      '书架还是空的',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      '支持本地 UTF-8 / GBK TXT，自动分章与记住阅读位置；原文仅存本机，不进云同步。',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 13,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 16),
                    Wrap(
                      spacing: 10,
                      runSpacing: 8,
                      alignment: WrapAlignment.center,
                      children: <Widget>[
                        FilledButton.icon(
                          onPressed: () => _pickBook(),
                          icon: const Icon(Icons.note_add_outlined),
                          label: const Text('导入 TXT'),
                        ),
                        OutlinedButton.icon(
                          onPressed: _showOnlineBooksSheet,
                          icon: const Icon(Icons.cloud_outlined),
                          label: const Text('在线书源'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            )
          : LayoutBuilder(builder:(ctx,c){
             final cols=c.maxWidth>=600?5:c.maxWidth<325||MediaQuery.textScalerOf(ctx).scale(12)>15?2:3;
             final first=_books.first;
             return CustomScrollView(slivers:[
              SliverToBoxAdapter(child:Card(color:cs.primaryContainer,margin:const EdgeInsets.all(12),child:ListTile(
                contentPadding:const EdgeInsets.symmetric(horizontal:16,vertical:8),
                leading:const Icon(Icons.auto_stories_rounded),title:Text(first.displayName,maxLines:2,overflow:TextOverflow.ellipsis),
                subtitle:Text('继续阅读 · 第 ${first.chapterIndex+1} 章'),trailing:const Icon(Icons.chevron_right),onTap:()=>_openBook(first)))),
              SliverPadding(padding:const EdgeInsets.all(12),sliver:SliverGrid.builder(
                gridDelegate:SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount:cols,mainAxisExtent:145+MediaQuery.textScalerOf(ctx).scale(36),crossAxisSpacing:10,mainAxisSpacing:12),
                itemCount:_books.length,itemBuilder:(_,i){
                  final book=_books[i];
                  final color=[cs.primaryContainer,cs.tertiaryContainer,cs.secondaryContainer][i%3];
                  return Material(color:color,clipBehavior:Clip.antiAlias,borderRadius:BorderRadius.circular(12),child:InkWell(
                    onTap:()=>_openBook(book),onLongPress:()=>_removeBook(book),
                    child:Container(decoration:BoxDecoration(border:Border(left:BorderSide(color:cs.onSurface.withValues(alpha:.12),width:5))),
                      padding:const EdgeInsets.fromLTRB(8,2,4,8),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
                        Align(alignment:Alignment.centerRight,child:IconButton(tooltip:'移出书架',icon:const Icon(Icons.more_horiz),onPressed:()=>_removeBook(book))),
                        Expanded(child:Text(book.displayName,style:const TextStyle(fontWeight:FontWeight.bold),overflow:TextOverflow.ellipsis,maxLines:3)),
                        Text('第 ${book.chapterIndex+1} 章\n${book.encoding}',style:const TextStyle(fontSize:11)),
                      ]))));
                })),
             ]);
           }),
    );
  }
}

class _TxtReaderView extends StatefulWidget {
  const _TxtReaderView({required this.book, required this.db});

  final LeisureMediaItem book;
  final LeisureDatabase db;

  @override
  State<_TxtReaderView> createState() => _TxtReaderViewState();
}

class _TxtReaderViewState extends State<_TxtReaderView> {
  final ScrollController _scroll = ScrollController();
  bool _loading = true;
  String? _error;
  String _fullText = '';
  TxtIndexResult? _index;
  int _chapterIndex = 0;
  double _fontSize = 17;
  double _lineHeight = 1.65;
  int _themeMode = -1; // 0: 米白纸色, 1: 纯白, 2: 夜间
  List<LeisureBookmark> _bookmarks = const <LeisureBookmark>[];

  @override
  void initState() {
    super.initState();
    _chapterIndex = widget.book.chapterIndex;
    _offset = widget.book.paragraphOffset;
    _scroll.addListener(_rememberScroll);
    _load();
  }

  @override
  void dispose() {
    _saveTimer?.cancel();
    unawaited(_saveProgress());
    _scroll.dispose();
    super.dispose();
  }

  int _offset = 0;
  Timer? _saveTimer;

  void _rememberScroll() {
    _offset = _scroll.offset.round();
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 500), _saveProgress);
  }

  void _restore(int offset) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      _offset = offset.clamp(0, _scroll.position.maxScrollExtent.floor());
      _scroll.jumpTo(_offset.toDouble());
      unawaited(_saveProgress());
    });
  }

  Future<void> _load() async {
    try {
      final (content, idx) = await loadTxtFileWithIndex(widget.book.uri);
      final bms = await widget.db.listBookmarks(
        widget.book.memberScope,
        widget.book.id,
      );
      if (!mounted) return;
      setState(() {
        _fullText = content;
        _index = idx;
        _chapterIndex = _chapterIndex.clamp(0, idx.chapters.length - 1);
        _bookmarks = bms;
        _loading = false;
      });
      _restore(widget.book.paragraphOffset);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '读取失败：$e';
        _loading = false;
      });
    }
  }

  Future<void> _saveProgress() async {
    if (_loading || _error != null) return;
    await widget.db.updateProgress(
      memberScope: widget.book.memberScope,
      itemId: widget.book.id,
      chapterIndex: _chapterIndex,
      paragraphOffset: _offset,
      encoding: _index?.encoding,
    );
  }

  Future<void> _addBookmark() async {
    final idx = _index;
    if (idx == null) return;
    final ch = idx.chapters[_chapterIndex];
    final bm = LeisureBookmark(
      id: const Uuid().v4(),
      memberScope: widget.book.memberScope,
      itemId: widget.book.id,
      chapterIndex: _chapterIndex,
      paragraphOffset: _offset,
      snippet: ch.title,
      createdAt: DateTime.now().millisecondsSinceEpoch,
    );
    await widget.db.addBookmark(bm);
    final bms = await widget.db.listBookmarks(
      widget.book.memberScope,
      widget.book.id,
    );
    if (!mounted) return;
    setState(() => _bookmarks = bms);
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('已添加书签')));
  }

  void _openTocAndBookmarks() {
    final idx = _index;
    if (idx == null) return;
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => DefaultTabController(
        length: 2,
        child: SizedBox(
          height: MediaQuery.sizeOf(ctx).height * 0.65,
          child: Column(
            children: <Widget>[
              const TabBar(
                tabs: <Widget>[
                  Tab(text: '目录'),
                  Tab(text: '书签'),
                ],
              ),
              Expanded(
                child: TabBarView(
                  children: <Widget>[
                    ListView.builder(
                      itemCount: idx.chapters.length,
                      itemBuilder: (context, i) => ListTile(
                        title: Text(
                          idx.chapters[i].title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        selected: i == _chapterIndex,
                        onTap: () {
                          Navigator.pop(ctx);
                          setState(() => _chapterIndex = i);
                          if (_scroll.hasClients) _scroll.jumpTo(0);
                          unawaited(_saveProgress());
                        },
                      ),
                    ),
                    _bookmarks.isEmpty
                        ? const Center(child: Text('还没有书签'))
                        : ListView.builder(
                            itemCount: _bookmarks.length,
                            itemBuilder: (context, i) {
                              final bm = _bookmarks[i];
                              return ListTile(
                                leading: const Icon(Icons.bookmark_outline),
                                title: Text(bm.snippet),
                                subtitle: Text('第 ${bm.chapterIndex + 1} 章'),
                                onTap: () {
                                  Navigator.pop(ctx);
                                  setState(
                                    () => _chapterIndex = bm.chapterIndex.clamp(
                                      0,
                                      idx.chapters.length - 1,
                                    ),
                                  );
                                  _restore(bm.paragraphOffset);
                                },
                              );
                            },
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

  Future<void> _searchInBook() async {
    final ctrl = TextEditingController();
    final q = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('书内搜索'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(hintText: '输入关键词'),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            child: const Text('搜索'),
          ),
        ],
      ),
    );
    if (q == null || q.isEmpty || _index == null) return;
    final pos = _fullText.indexOf(q);
    if (pos == -1) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('未找到「$q」')));
      return;
    }
    final targetChapter = _index!.chapters.indexWhere(
      (c) => pos >= c.startOffset && pos < c.endOffset,
    );
    if (targetChapter != -1 && mounted) {
      setState(() => _chapterIndex = targetChapter);
      _restore(0);
      unawaited(_saveProgress());
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('已跳转到「${_index!.chapters[targetChapter].title}」'),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final bg = switch (_themeMode) {
      -1 => Theme.of(context).scaffoldBackgroundColor,
      1 => Colors.white,
      2 => const Color(0xFF16181D),
      _ => const Color(0xFFF6F1E7),
    };
    final fg = _themeMode == -1
        ? cs.onSurface
        : _themeMode == 2
        ? const Color(0xFFDCDCDC)
        : const Color(0xFF23201C);
    final idx = _index;
    final chapter = idx?.chapters[_chapterIndex];
    final body = chapter == null
        ? ''
        : _fullText.substring(chapter.startOffset, chapter.endOffset).trim();

    return Scaffold(
      backgroundColor: bg,
      appBar: AppBar(
        backgroundColor: bg,
        foregroundColor: fg,
        elevation: 0,
        title: Text(
          chapter?.title ?? widget.book.displayName,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        actions: <Widget>[
          IconButton(
            tooltip: '书内搜索',
            onPressed: _searchInBook,
            icon: const Icon(Icons.search_rounded),
          ),
          IconButton(
            tooltip: '添加书签',
            onPressed: _addBookmark,
            icon: const Icon(Icons.bookmark_add_outlined),
          ),
          IconButton(
            tooltip: '目录与书签',
            onPressed: _openTocAndBookmarks,
            icon: const Icon(Icons.list_rounded),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
          ? Center(
              child: Text(_error!, style: TextStyle(color: fg)),
            )
          : Column(
              children: <Widget>[
                if (idx != null && !idx.utf8Valid)
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 8,
                    ),
                    color: Colors.amber.withValues(alpha: 0.2),
                    child: Text(
                      '已使用 GBK 解码',
                      style: TextStyle(fontSize: 12, color: fg),
                    ),
                  ),
                Expanded(
                  child: SingleChildScrollView(
                    controller: _scroll,
                    padding: const EdgeInsets.fromLTRB(20, 12, 20, 28),
                    child: Text(
                      body,
                      style: TextStyle(
                        fontSize: _fontSize,
                        height: _lineHeight,
                        color: fg,
                      ),
                    ),
                  ),
                ),
                SafeArea(
                  top: false,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      color: bg,
                      border: Border(
                        top: BorderSide(color: fg.withValues(alpha: 0.12)),
                      ),
                    ),
                    child: Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      children: <Widget>[
                        TextButton(
                          onPressed: _chapterIndex > 0
                              ? () {
                                  setState(() => _chapterIndex--);
                                  if (_scroll.hasClients) _scroll.jumpTo(0);
                                  unawaited(_saveProgress());
                                }
                              : null,
                          child: const Text('上一章'),
                        ),
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            IconButton(
                              tooltip: '字号减小',
                              onPressed: () => setState(
                                () => _fontSize = (_fontSize - 1).clamp(13, 28),
                              ),
                              icon: Icon(
                                Icons.text_decrease_rounded,
                                color: fg,
                                size: 19,
                              ),
                            ),
                            IconButton(
                              tooltip: '字号增大',
                              onPressed: () => setState(
                                () => _fontSize = (_fontSize + 1).clamp(13, 28),
                              ),
                              icon: Icon(
                                Icons.text_increase_rounded,
                                color: fg,
                                size: 19,
                              ),
                            ),
                            IconButton(
                              tooltip: '调整行距',
                              onPressed: () => setState(
                                () => _lineHeight = _lineHeight >= 2
                                    ? 1.3
                                    : _lineHeight + 0.35,
                              ),
                              icon: Icon(
                                Icons.format_line_spacing,
                                color: fg,
                                size: 19,
                              ),
                            ),
                            IconButton(
                              tooltip: '切换阅读色',
                              onPressed: () => setState(
                                () => _themeMode = _themeMode == 2
                                    ? -1
                                    : _themeMode + 1,
                              ),
                              icon: Icon(
                                Icons.palette_outlined,
                                color: fg,
                                size: 19,
                              ),
                            ),
                          ],
                        ),
                        TextButton(
                          onPressed:
                              idx != null &&
                                  _chapterIndex + 1 < idx.chapters.length
                              ? () {
                                  setState(() => _chapterIndex++);
                                  if (_scroll.hasClients) _scroll.jumpTo(0);
                                  unawaited(_saveProgress());
                                }
                              : null,
                          child: const Text('下一章'),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
    );
  }
}
