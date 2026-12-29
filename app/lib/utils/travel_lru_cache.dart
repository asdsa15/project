/// 小型、确定性的 LRU 缓存。Dart 的 LinkedHashMap 保持插入顺序；
/// 命中时移除再插入以提升为最近使用，容量满时只逐出最久未使用项。
class TravelLruCache<K, V> {
  TravelLruCache({this.capacity = 48}) : assert(capacity > 0);

  final int capacity;
  final Map<K, V> _entries = <K, V>{};

  int get length => _entries.length;
  int hits = 0;
  int misses = 0;
  int evictions = 0;

  V? operator [](K key) {
    final value = _entries.remove(key);
    if (value == null) {
      misses += 1;
      return null;
    }
    hits += 1;
    _entries[key] = value;
    return value;
  }

  void put(K key, V value) {
    final old = _entries.remove(key);
    if (old != null) {
      _entries[key] = value;
      return;
    }
    while (_entries.length >= capacity) {
      _entries.remove(_entries.keys.first);
      evictions += 1;
    }
    _entries[key] = value;
  }

  bool containsKey(K key) => _entries.containsKey(key);
  Iterable<K> get keys => _entries.keys;
  void clear() => _entries.clear();
}
