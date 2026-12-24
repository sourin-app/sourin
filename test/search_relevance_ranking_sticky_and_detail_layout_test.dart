import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/models.dart';
import 'package:sourin_spike/core/source_origin_display.dart'
    show EntryQualityCache;
import 'package:sourin_spike/core/title_match.dart';

void main() {
  const query = '凡人修仙传';
  test('完整标题过滤短前缀，兼容衍生标题、全角与短词顺序', () {
    expect(isRelevantSearchTitle(query, '凡人歌'), isFalse);
    expect(isRelevantSearchTitle(query, '凡人'), isFalse);
    expect(isRelevantSearchTitle(query, '《凡人修仙传》仙界篇'), isTrue);
    expect(isRelevantSearchTitle(query, '凡人修仙之仙界篇'), isTrue);
    expect(isRelevantSearchTitle('ＡＢ', 'a - b ４Ｋ'), isTrue);
    expect(isRelevantSearchTitle('人生', '生人'), isFalse);
    expect(isRelevantSearchTitle('人生', '人之一生'), isTrue);
    expect(isRelevantSearchTitle('2012', '2012'), isTrue);
    expect(isRelevantSearchTitle('2012', '《2012》 4K'), isTrue);
    expect(isRelevantSearchTitle('三体 第二季', '三体 S02'), isTrue);
  });
  test('正片数量排除年份、预告与分辨率', () {
    int count(String note) =>
        extractEpisodeCountHint(MediaItem(id: 'a', title: query, note: note));
    expect(count('更新至 205 集 · 第206集预告'), 205);
    expect(count('全1080P / 2024年 / 2160P'), 0);
    expect(count('EP.23'), 23);
    expect(count('共 20 话'), 20);
    expect(count('12集全'), 12);
    expect(count('预告第206集'), 0);
    expect(
      extractEpisodeCountHint(
        const MediaItem(id: 'a', title: query, badges: ['4K', '全205集']),
      ),
      205,
    );
  });
  test('普通搜索保留衍生结果，但再多集数与 4K 也不能排在同名正片前', () {
    const original = MediaItem(id: 'a', title: query, note: '全1集');
    const annual = MediaItem(id: 'b', title: '凡人修仙传（年番）');
    for (final suffix in ['仙界篇', '剧情揭秘', '解说', '番外篇', '第二季', '剧场版']) {
      final title = '$query$suffix';
      final other = MediaItem(id: 'c', title: title, note: '全1899集 4K');
      expect(isRelevantSearchTitle(query, title), isTrue, reason: title);
      final max = maxEpisodeHint([original, annual, other]);
      final otherScore = rankedMediaScore(query, other, max);
      for (final feature in [original, annual]) {
        expect(
          rankedMediaScore(query, feature, max),
          greaterThan(otherScore),
          reason: '${feature.title} 应在 $title 之前',
        );
      }
      expect(
        dualOverlapRankScore(searchTitleScore(query, title), max, max),
        lessThan(dualOverlapRankScore(1, 1, max)),
        reason: title,
      );
    }
  });
  test('年份冲突不能因归一化而得满分，长标题模糊命中不能越过同名档', () {
    const old = MediaItem(id: 'a', title: '沙丘（1984）', note: '全999集 4K');
    const feature = MediaItem(id: 'b', title: '沙丘 2021');
    expect(
      rankedMediaScore(feature.title, feature, 999),
      greaterThan(rankedMediaScore(feature.title, old, 999)),
    );
    const oldYear = MediaItem(
      id: 'e',
      title: '沙丘',
      year: '1984',
      note: '全999集 4K',
    );
    expect(
      rankedMediaScore(feature.title, feature, 999),
      greaterThan(rankedMediaScore(feature.title, oldYear, 999)),
    );
    const long = '无职转生第三季到了异世界就拿出真本事';
    const altered = MediaItem(
      id: 'c',
      title: '无职转生第三季到了异世界就拿出真本领',
      note: '全999集 4K',
    );
    expect(
      rankedMediaScore(long, const MediaItem(id: 'd', title: long), 999),
      greaterThan(rankedMediaScore(long, altered, 999)),
    );
  });
  test('同名正片档内清晰度优先于集数，同清晰度下集数多者在前', () {
    const hd = MediaItem(id: 'hd', title: query, note: '全205集 1080P');
    const shortUhd = MediaItem(id: 'short', title: query, note: '全12集 4K');
    const shortHd = MediaItem(id: 'short-hd', title: query, note: '全12集 1080P');
    double rank(MediaItem item) => rankedMediaScore(query, item, 205);
    expect(rank(shortUhd), greaterThan(rank(hd)));
    expect(rank(hd), greaterThan(rank(shortHd)));
    for (final uhd in const [
      MediaItem(id: 'title', title: '$query 4K', note: '全205集'),
      MediaItem(id: 'note', title: query, note: '更新至204集 4K'),
      MediaItem(id: 'badge', title: query, note: '全205集', badges: ['2160P']),
    ]) {
      expect(rank(uhd), greaterThan(rank(hd)), reason: uhd.id);
      expect(rank(uhd), greaterThan(rank(shortUhd)), reason: '${uhd.id} 同4K下集数更多');
    }
  });
  test('同源不同作品的画质不串用，实测优先于标题或备注的声明', () {
    EntryQualityCache.debugReset();
    addTearDown(EntryQualityCache.debugReset);
    const measured = MediaItem(id: 'p:1', title: query, note: '全205集');
    const claimed = MediaItem(id: 'p:2', title: query, note: '全205集 4K');
    double rank(MediaItem item) => rankedMediaScore(query, item, 205);
    final hintScore = rank(claimed);
    expect(rank(measured), lessThan(hintScore));
    EntryQualityCache.recordMeasured('p', '1', height: 720);
    expect(rank(claimed), hintScore);
    expect(rank(measured), greaterThan(hintScore));
    EntryQualityCache.recordMeasured('p', '2', height: 2160);
    expect(rank(claimed), greaterThan(rank(measured)));
  });
  test('同池交叉排序：完整同名 > 完整变体 > 残缺同名', () {
    const full = MediaItem(id: 'a', title: query, note: '更新至205集');
    const alt = MediaItem(id: 'b', title: '凡人修仙传（年番）', note: '全205集');
    const short = MediaItem(id: 'c', title: query, note: '全12集');
    final max = maxEpisodeHint([full, alt, short]);
    expect(max, 205);
    double rank(MediaItem item) => rankedMediaScore(query, item, max);
    expect(rank(full), 1);
    expect(rank(alt), lessThan(rank(full)));
    expect(rank(alt), greaterThan(rank(short)));
    expect(dualOverlapRankScore(1, 0, 0).isFinite, isTrue);
  });
}
