/// 64-slot bitmask stored as two 32-bit unsigned halves so bitwise operations
/// stay exact on `dart2js` (where Dart `int` bitwise shifts truncate to 32 bits).
///
/// Bit `slot - 1` corresponds to player slot `slot` (`1..64`):
/// - `lo` holds slots `1..32`
/// - `hi` holds slots `33..64`
final class SlotMask {
  const SlotMask(int lo, int hi) : lo = lo & 0xFFFFFFFF, hi = hi & 0xFFFFFFFF;

  final int lo;
  final int hi;

  static const SlotMask all = SlotMask(0xFFFFFFFF, 0xFFFFFFFF);
  static const SlotMask none = SlotMask(0, 0);

  factory SlotMask.ofSlot(int slot) {
    if (slot < 1 || slot > 64) {
      throw RangeError.range(slot, 1, 64, 'slot');
    }
    if (slot <= 32) {
      return SlotMask(1 << (slot - 1), 0);
    }
    return SlotMask(0, 1 << (slot - 33));
  }

  bool get isEmpty => lo == 0 && hi == 0;
  bool get isNotEmpty => lo != 0 || hi != 0;

  bool contains(int slot) {
    if (slot < 1 || slot > 64) return false;
    if (slot <= 32) {
      return (lo & (1 << (slot - 1))) != 0;
    }
    return (hi & (1 << (slot - 33))) != 0;
  }

  SlotMask operator |(SlotMask other) => SlotMask(lo | other.lo, hi | other.hi);
  SlotMask operator &(SlotMask other) => SlotMask(lo & other.lo, hi & other.hi);
  SlotMask operator ~() => SlotMask(~lo, ~hi);

  @override
  bool operator ==(Object other) =>
      other is SlotMask && other.lo == lo && other.hi == hi;

  @override
  int get hashCode => Object.hash(lo, hi);

  @override
  String toString() =>
      'SlotMask(0x${hi.toRadixString(16).padLeft(8, '0')}${lo.toRadixString(16).padLeft(8, '0')})';
}
