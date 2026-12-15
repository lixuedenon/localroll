// apps/desktop/lib/services/pen_controls.dart
import 'dart:ui' show Color;

import 'package:flutter/foundation.dart';
import 'package:localroll_ink/localroll_ink.dart' show CandleKind, StampShape;

/// What the pen's toolbar shows and does. The pen itself
/// ([PenOverlay]) in LocalRoll; in the floating panel (its own small
/// window) a stand-in that passes everything on to LocalRoll.
abstract class PenControls implements Listenable {
  bool get draw;
  String get tool;
  Color get color;
  int get level;
  bool get canUndo;
  bool get canRedo;
  bool get selected;
  bool get hasNumbers;
  int get sheet;
  int get sheets;
  int get board;
  bool get highlight;
  bool get fade;
  bool get autoReturn;
  bool get penDraws;
  int get toggleKey;
  bool get perWindow;

  /// Rectangles, ovals, bubbles: 0 hollow, 1 see-through, 2 solid.
  int get fill;

  /// The next bubble's look (0 square … 4 thought).
  int get bubble;

  /// A bubble is chosen or drawn next: its words' colour can be chosen.
  bool get bubbleWords;

  /// The words' own colour (ARGB; 0: as the edge).
  int get wordColor;
  void setWordColor(int argb);

  /// The right-click panel asked the toolbar for something only it can do
  /// ([ask]: 'stamp'): counted up each time.
  int get askNo;
  String get ask;
  ({int x, int y})? get textAt;

  /// The words already there when a text is being changed ('' for new).
  String get textWords;

  void setDraw(bool on);
  void setTool(String t);
  Future<void> setStamp(StampShape shape);
  void setCandle(int up, int down, CandleKind kind);
  void setColor(Color c);
  void setLevel(int l);
  void undo();
  void redo();
  void clearPage();
  void deleteSelected();
  void renumber();
  void newPage();
  void prevPage();
  void nextPage();
  void setBoard(int b);
  void setHighlight(bool on);
  void setFade(bool on);
  void setAutoReturn(bool on);
  void setPenDraws(bool on);
  void setPerWindow(bool on);
  void setFill(int f);

  /// A bubble's look; its tool then.
  void setBubble(int k);
  void setToggleKey(int vk);
  void putText(String words);
}
