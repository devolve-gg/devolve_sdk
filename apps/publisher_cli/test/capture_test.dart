import 'dart:io';
import 'dart:typed_data';

import 'package:devolve_publisher_cli/src/capture_browser.dart';
import 'package:devolve_publisher_cli/src/capture_frames.dart';
import 'package:devolve_publisher_cli/src/card_image.dart';
import 'package:devolve_publisher_cli/src/capture_store.dart';
import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:image/image.dart' as image;
import 'package:test/test.dart';

Uint8List picture(int x) {
  final frame = image.Image(width: 128, height: 72);
  image.fillRect(
    frame,
    x1: x,
    x2: x + 12,
    y1: 10,
    y2: 40,
    color: image.ColorRgb8(200, 100, 0),
  );
  return image.encodeJpg(frame);
}

void main() {
  test('card art is smaller and leaves small or unreadable sources alone', () {
    final img = image.Image(width: 384, height: 256);
    for (final p in img) {
      p
        ..r = (p.x * 17) % 256
        ..g = (p.y * 23) % 256
        ..b = (p.x * p.y) % 256;
    }
    final data = image.encodeJpg(img);
    final card = cardImage(HubImage(data, mimeType: 'image/jpeg'))!;
    expect(card.bytes.length, lessThan(data.length));
    expect(image.decodeJpg(Uint8List.fromList(card.bytes))!.width, 128);
    expect(cardImage(card), isNull);
    expect(cardImage(HubImage(Uint8List(18000))), isNull);
  });

  test('checks ordered screenshot selection', () {
    expect(screenshotNumbers('4,1,2'), [4, 1, 2]);
    for (final invalid in [
      '',
      '-1',
      '1,1',
      '3,',
      '2.1',
      '01',
      '0',
      '9',
      '../',
    ]) {
      expect(
        () => screenshotNumbers(invalid),
        throwsA(isA<PublishingException>()),
      );
    }
  });

  test('rejects blank, duplicate and oversized frames and spreads choices', () {
    final frames = CaptureFrames();
    final blank = image.Image(width: 128, height: 72)
      ..clear(image.ColorRgb8(255, 0, 0));
    expect(frames.add(image.encodeJpg(blank)), isFalse);
    expect(frames.add(Uint8List(captureByteLimit + 1)), isFalse);
    final shots = List.generate(12, (i) => picture(i * 8));
    for (final shot in shots) {
      expect(frames.add(shot), isTrue);
      expect(frames.add(shot), isFalse);
    }
    expect(frames.candidates, hasLength(8));
    expect(frames.candidates.first, shots.first);
    expect(frames.candidates.last, shots.last);
  });

  group('private preview gallery', () {
    late Directory home;
    late CaptureStore store;
    final shots = [picture(0), picture(20)];
    final stale = throwsA(isA<PublishingException>());
    setUp(() async {
      home = await Directory.systemTemp.createTemp('devolve-capture-test-');
      addTearDown(() => home.delete(recursive: true));
      store = CaptureStore(home.path, 'a' * 32);
      await store.save(shots, 'devolve publish RELEASE --config "<script>"');
    });
    test(
      'picker binds selection to the run and reads only chosen files',
      () async {
        final html = await store.review.readAsString();
        expect(html, contains('--capture-id ${store.id}'));
        expect(html, contains('&lt;script&gt;'));
        final gallery = await store.read([2, 1], expectedId: store.id);
        expect(gallery.map((s) => s.bytes), shots.reversed);
        expect(gallery.first.mimeType, 'image/jpeg');
        await expectLater(store.read([1], expectedId: 'b' * 32), stale);
        await expectLater(store.read([3]), stale);
        await File('${store.directory.path}/1.jpg').writeAsBytes(shots[1]);
        await expectLater(store.read([1]), stale);
        expect((await store.read([2])).single.bytes, shots[1]);
        await store.discard();
        await expectLater(store.read([2]), stale);
      },
    );
    test(
      'expired galleries are refused and cleanup keeps recent files',
      () async {
        await CaptureStore.expire(home.path);
        expect(await store.review.exists(), isTrue);
        final old = DateTime.now().subtract(const Duration(days: 8));
        await File('${store.directory.path}/shots.json').setLastModified(old);
        await expectLater(store.read([1]), stale);
        await CaptureStore.expire(home.path);
        expect(await store.review.exists(), isFalse);
      },
    );
  });

  test(
    'Chrome follows game pages, captures the HUD and stops outside the preview',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final visited = <String>[];
      server.listen((req) async {
        req.response.headers.contentType = ContentType.html;
        final outside = req.uri.path != '/preview/';
        final title = !outside && !req.uri.hasQuery;
        visited.add(req.uri.toString());
        if (title) {
          req.response.write(
            '<script>location.replace("?page=game.html")</script>',
          );
          await req.response.close();
          return;
        }
        if (!outside) {
          req.response.write(
            '<script>setTimeout(() => location.assign("/other/"), 1500)</script>',
          );
        }
        req.response.write('''
        <style>iframe {position:fixed; inset:0; width:100%; height:100%; border:none;}
        .dv-dock {position:fixed;inset:0;background:lime;z-index:2}</style>
        <main data-entry="index.html">
        <iframe title="Game" sandbox="allow-scripts" srcdoc="
          <style>body{margin:0;background:#222}</style>
          <div style='height:60px;background:${outside ? 'lime' : 'red'}'>Score</div>
          <canvas width='1280' height='600' style='background:blue'></canvas>"></iframe>
        <div class="dv-dock">Host menu</div></main>''');
        await req.response.close();
      });
      final url = Uri.parse('http://127.0.0.1:${server.port}/preview/');
      final shots = await capturePreview(
        url,
        headless: true,
        interval: const Duration(milliseconds: 500),
        duration: const Duration(seconds: 3),
      );
      expect(visited, containsAll(['/preview/?page=game.html', '/other/']));
      final imageData = image.decodeJpg(shots.single)!;
      expect((imageData.width, imageData.height), (1280, 720));
      expect(imageData.getPixel(300, 20).r, greaterThan(200));
      expect(imageData.getPixel(300, 100).b, greaterThan(200));
    },
    skip: Platform.environment['DEVOLVE_TEST_CHROME'] != '1',
  );
}
