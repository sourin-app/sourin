import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/title_match.dart';

void main() {
  group('extractCoreWorkTitle', () {
    test('剔除剧场版/季数/版本/画质/年份修饰词并保留核心片名', () {
      expect(extractCoreWorkTitle('颂乐人偶 剧场版'), '颂乐人偶');
      expect(extractCoreWorkTitle('凡人修仙传 2020'), '凡人修仙传');
      expect(extractCoreWorkTitle('大话西游之大圣娶亲加长纪念版'), '大话西游之大圣娶亲');
      expect(extractCoreWorkTitle('无职转生 第三季 4K 蓝光 中字'), '无职转生');
      expect(extractCoreWorkTitle('名侦探柯南 剧场版 第27部 HD 国语'), '名侦探柯南');
      expect(extractCoreWorkTitle('2012'), '2012');
    });
  });

  group('isNonFeatureClipTitle', () {
    test('识别删减片段/预告/花絮/解说/PV 等非正片噪声且不误伤未删减或目标本身含词', () {
      expect(
        isNonFeatureClipTitle('mujica剧场版删减片段（）', target: '颂乐人偶 剧场版'),
        isTrue,
      );
      expect(
        isNonFeatureClipTitle('三体 终极预告', target: '三体'),
        isTrue,
      );
      expect(
        isNonFeatureClipTitle('几分钟看完三体解说', target: '三体'),
        isTrue,
      );
      expect(
        isNonFeatureClipTitle('颂乐人偶 PV', target: '颂乐人偶 剧场版'),
        isTrue,
      );
      expect(
        isNonFeatureClipTitle('精彩cut合集', target: '三体'),
        isTrue,
      );
      expect(
        isNonFeatureClipTitle('大话西游之大圣娶亲 未删减版', target: '大话西游之大圣娶亲'),
        isFalse,
      );
      expect(
        isNonFeatureClipTitle('幕后玩家 1080P', target: '幕后玩家'),
        isFalse,
      );
      expect(
        isNonFeatureClipTitle('Madagascar 2005', target: 'Madagascar'),
        isFalse,
      );
    });
  });

  group('isExactWorkSwitchMatch', () {
    test('仅忽略合法标注，兼容年番、全角、语言、季号写法与单方年份', () {
      for (final (target, candidate) in const [
        ('凡人修仙传', '《凡人修仙传》（年番） ４Ｋ 国语版 全205集'),
        ('凡人修仙传 2020', '【1080P】凡人修仙传 年番'),
        ('凡人修仙传 第二季', '凡人修仙传 S02 1080P'),
        ('凡人修仙传 第2季', '凡人修仙传 Season 2'),
        ('颂乐人偶 剧场版', '颂乐人偶 剧场版 2025 1080P'),
        ('沙丘 2021', '沙丘（2021版）蓝光'),
        ('2012', '《2012》 4K'),
        ('2012', '2012（2009） 1080P'),
        ('测试 第十二季', '测试 S12'),
        ('幕后玩家', '幕后玩家 未删减版'),
      ]) {
        expect(
          isExactWorkSwitchMatch(target, candidate),
          isTrue,
          reason: '$target → $candidate',
        );
        expect(
          isExactWorkSwitchMatch(candidate, target),
          isTrue,
          reason: '$candidate → $target',
        );
      }
    });

    test('不跨季、分部、媒介、番外和已知年份换源', () {
      for (final (target, candidate) in const [
        ('凡人修仙传', '凡人修仙传 第二季'),
        ('凡人修仙传 第一季', '凡人修仙传 第二季 4K'),
        ('凡人修仙传 S02', '凡人修仙传 Season 3'),
        ('沙丘 第一部', '沙丘 第二部'),
        ('三体', '三体剧场版'),
        ('三体电影版', '三体剧版'),
        ('三体 TV', '三体 The Movie'),
        ('三体 动画版', '三体 真人版'),
        ('三体', '三体 番外篇'),
        ('三体', '三体 特别篇'),
        ('沙丘（1984）', '沙丘 2021 4K'),
        ('沙丘 1984版', '沙丘 ２０２１版'),
        ('2012', '2013'),
        ('2012（2009）', '2012（2024）'),
        ('1984电影版', '电影版'),
      ]) {
        expect(
          isExactWorkSwitchMatch(target, candidate),
          isFalse,
          reason: '$target → $candidate',
        );
        expect(
          isExactWorkSwitchMatch(candidate, target),
          isFalse,
          reason: '$candidate → $target',
        );
      }
    });

    test('空核心、额外实词与非正片不得通过严格换源', () {
      for (final title in ['凡人修仙传剧情揭秘', '凡人修仙传仙界篇', '凡人修仙传解说 4K']) {
        expect(isExactWorkSwitchMatch('凡人修仙传', title), isFalse, reason: title);
      }
      expect(isExactWorkSwitchMatch('4K', '1080P'), isFalse);
      expect(isExactWorkSwitchMatch('  ', '  '), isFalse);
    });
  });

  group('isRelevantWorkMatch', () {
    test('彻底拦截颂乐人偶剧场版误匹配并放行正片合理变体', () {
      expect(
        isRelevantWorkMatch('颂乐人偶 剧场版', 'mujica剧场版删减片段（）'),
        isFalse,
      );
      expect(
        isRelevantWorkMatch('颂乐人偶 剧场版', 'mujica剧场版'),
        isFalse,
      );
      expect(
        isRelevantWorkMatch('颂乐人偶 剧场版', 'BanG Dream! Ave Mujica'),
        isFalse,
      );
      expect(
        isRelevantWorkMatch('猫 剧场版', '狗 剧场版'),
        isFalse,
      );
      expect(
        isRelevantWorkMatch('颂乐人偶 剧场版', '颂乐人偶 剧场版 2025'),
        isTrue,
      );
      expect(
        isRelevantWorkMatch('颂乐人偶 剧场版', '颂乐人偶'),
        isTrue,
      );
      expect(
        isRelevantWorkMatch('凡人修仙传', '凡人修仙传 2020'),
        isTrue,
      );
      expect(
        isRelevantWorkMatch('大话西游之大圣娶亲', '大话西游之大圣娶亲加长纪念版'),
        isTrue,
      );
      expect(
        isRelevantWorkMatch('大话西游之大圣娶亲', '大话西游之大圣娶亲 未删减版'),
        isTrue,
      );
      expect(
        isRelevantWorkMatch('无职转生 第三季', '无职转生 第三季 到了异世界就拿出真本事 全14话'),
        isTrue,
      );
    });
  });
}
