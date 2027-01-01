import '../rendering/line_layout_cache.dart';
import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart' hide Decoration;
import 'package:flutter/services.dart';
import '../../app/ide_session.dart';
import '../../core/opencode/tools.dart'
    show EditorCall, SymbolLocation, codeGraphChanges, editorCallers, editorLocations, supportsCallHints;
import '../../core/completion/project_completion.dart';
import '../../languages/language_registry.dart';
import '../../languages/document_syntax.dart';
import '../document/editing_actions.dart';
import '../document/flutter_widget_actions.dart';
import '../../core/naming/naming_diagnostics.dart';
import '../../core/naming/naming_rules.dart';
import '../buffer/text_buffer.dart';
import '../document/editor_controller.dart';
import '../viewport/editor_viewport.dart';
import '../input/keyboard_mapping.dart';
import '../rendering/code_painter.dart';
import '../rendering/expanded_line.dart';
import 'hex_color_picker.dart';
import 'callers_sheet.dart';
import 'call_tree_sheet.dart';
import 'symbol_preview.dart';
import 'rename_symbol_dialog.dart';

bool _foldableDeclaration(String line) {
  final trimmed = line.trim();
  if (RegExp(
    r'\b(?:class|enum|interface|mixin|extension|struct|record|namespace)\b',
  ).hasMatch(trimmed)) {
    return true;
  }
  if ({'if', 'for', 'while', 'switch', 'catch', 'try', 'else', 'do'}.any(
    (keyword) =>
        trimmed.startsWith('$keyword ') || trimmed.startsWith('$keyword('),
  )) {
    return false;
  }
  return RegExp(
    r'[A-Za-z_$][\w$<>?,.\[\] ]*\([^;]*\)\s*(?:async\s*)?\{?$',
  ).hasMatch(trimmed);
}

@visibleForTesting
List<FoldingRegion> foldingRegionsForLines(List<String> lines) {
  final stack = <({int startLine, bool foldable})>[];
  final regions = <FoldingRegion>[];
  var previousContent = 0;
  for (var line = 0; line < lines.length; line++) {
    final raw = lines[line];
    final trimmed = raw.trim();
    var startLine = line;
    var declaration = raw;
    if (trimmed == '{' && line > 0) {
      startLine = previousContent;
      declaration = lines[previousContent];
    }
    for (final unit in raw.codeUnits) {
      if (unit == 0x7b) {
        stack.add((
          startLine: startLine,
          foldable: _foldableDeclaration(declaration),
        ));
      } else if (unit == 0x7d && stack.isNotEmpty) {
        final opened = stack.removeLast();
        if (opened.foldable && line > opened.startLine) {
          regions.add(FoldingRegion(opened.startLine, line));
        }
      }
    }
    if (trimmed.isNotEmpty && trimmed != '{') previousContent = line;
  }
  regions.sort((a, b) => a.startLine.compareTo(b.startLine));
  return regions;
}

// Script folding ignores braces inside strings and comments. Multiline template
// literals are folds themselves (e.g. Angular inline styles and templates).
List<FoldingRegion> scriptFoldingRegions(List<String> lines) {
  final stack = <({int line, int close})>[];
  final ends = <int, int>{};
  int? quote;
  var quoteStart = 0;
  var blockComment = false;
  var commentStart = 0;
  void region(int start, int end) {
    if (end > start && end > (ends[start] ?? start)) ends[start] = end;
  }

  for (var line = 0; line < lines.length; line++) {
    final text = lines[line];
    for (var i = 0; i < text.length; i++) {
      final c = text.codeUnitAt(i);
      final next = i + 1 < text.length ? text.codeUnitAt(i + 1) : 0;
      if (blockComment) {
        if (c == 42 && next == 47) {
          blockComment = false;
          region(commentStart, line);
          i++;
        }
        continue;
      }
      if (quote != null) {
        if (c == 92) {
          i++;
          continue;
        }
        if (c == quote) {
          if (quote == 96) region(quoteStart, line);
          quote = null;
        }
        continue;
      }
      if (c == 47 && next == 47) break;
      if (c == 47 && next == 42) {
        blockComment = true;
        commentStart = line;
        i++;
        continue;
      }
      if (c == 34 || c == 39 || c == 96) {
        quote = c;
        quoteStart = line;
        continue;
      }
      if (c == 123 || c == 91 || (c == 40 && text.trimLeft().startsWith('@'))) {
        stack.add((
          line: line,
          close: c == 123
              ? 125
              : c == 91
              ? 93
              : 41,
        ));
      } else if (stack.isNotEmpty && c == stack.last.close) {
        final open = stack.removeLast();
        region(open.line, line);
      }
    }
  }
  final starts = ends.keys.toList()..sort();
  return [for (final start in starts) FoldingRegion(start, ends[start]!)];
}

/// Custom text surface; TextInputClient integrates platform IME without TextField.
class CodeEditor extends StatefulWidget {
  const CodeEditor({
    super.key,
    required this.controller,
    required this.session,
    this.language,
  });
  final EditorController controller;
  final IdeSession session;
  final LanguageDefinition? language;
  @override
  State<CodeEditor> createState() => _CodeEditorState();
}

class _CodeEditorState extends State<CodeEditor>
    with WidgetsBindingObserver
    implements TextInputClient {
  bool get _android => defaultTargetPlatform == TargetPlatform.android;

  @override
  void didChangeMetrics() {
    // Scaffold consumes the keyboard inset before the editor sees MediaQuery.
    if (_android && mounted && _focus.hasFocus) _repaint();
  }

  final _syntax = DocumentSyntax();
  final _layouts = LineLayoutCache();
  final _focus = FocusNode(debugLabel: 'Code editor');
  final _scroll = ScrollController();
  final _horizontal = ScrollController();
  StreamSubscription<void>? _subscription;
  StreamSubscription<String>? _graphSubscription;
  final _preview = SymbolPreview();
  String get _treeLabel => Localizations.localeOf(context).languageCode == 'ru'
      ? 'Дерево вызовов' : 'Call hierarchy';

  Timer? _hintTimer;
  int _hintRequest = 0;
  (String,String)? _hintFile;
  Map<int,List<EditorCall>> _hints = const {};
  TextInputConnection? _connection;
  bool _attachScheduled = false;
  bool _revealScheduled = false;
  TextEditingValue _ime = TextEditingValue.empty;
  bool _receiving = false;
  final _editing = EditingActions();
  double _height = 400;
  int? _dragAnchor;
  Timer? _completionTimer;
  final Set<int> _collapsedFolds = {};
  final List<Rect> _colorRects = [];
  List<CompletionSymbol> _completions = const [];
  int _completionSelection = 0;
  double get _fontSize => widget.session.settings.fontSize;
  double get _lineHeight => _fontSize * 1.6;
  final _naming = NamingDiagnostics();
  Timer? _namingTimer;
  Object? _namingSource;
  String _namingKey = '';
  List<Decoration> _namingDecorations = [];

  void _scheduleNaming() {
    final profile = NamingProfile.forProject(
      widget.session.settings,
      widget.session.workspaceRoot,
      widget.language?.id ?? '',
    );
    final key =
        '${_editor.revision}:${widget.language?.id}:${widget.session.workspaceRoot}:${profile.key}';
    if (identical(_namingSource, _editor) && _namingKey == key) return;
    _namingSource = _editor;
    _namingKey = key;
    _namingTimer?.cancel();
    _namingDecorations = [];
    if (!profile.enabled) return;
    _namingTimer = Timer(const Duration(milliseconds: 180), () {
      if (!mounted) return;
      _namingDecorations = _naming.analyze(_editor, widget.language, profile);
      _repaint();
    });
  }

  EditorController get _editor => widget.controller;
  TextStyle get _style => TextStyle(
    fontFamily: widget.session.settings.get('fontFamily') as String,
    fontSize: _fontSize,
    height: 1.6,
    fontFeatures: const [
      FontFeature.disable('liga'),
      FontFeature.disable('calt'),
    ],
    color: Color(widget.session.theme.color('foreground')),
  );
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _graphSubscription = codeGraphChanges.listen((root) {
      if (mounted && root == _hintFile?.$1) _syncHints(refresh:true);
    });
    _syncHints();
    _subscription = _editor.changes.listen((_) => _onChange());
    _focus.addListener(_focusChanged);
    _scroll.addListener(_preview.hide);
    _horizontal.addListener(_preview.hide);
    _scroll.addListener(_repaint);
    _horizontal.addListener(_repaint);
    _scheduleReveal();
  }

  void _repaint() {
    if (mounted) setState(() {});
  }

  @override
  void didUpdateWidget(CodeEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncHints();
    if (oldWidget.controller != _editor) {
      _preview.hide();
      _subscription?.cancel();
      _subscription = _editor.changes.listen((_) => _onChange());
      _collapsedFolds.clear();
      _layouts.clear();
      _scheduleReveal();
      _completions = const [];
      if (_focus.hasFocus) {
        if (_android && View.of(context).viewInsets.bottom == 0) {
          _syncIme();
        } else {
          _attach();
        }
      }
    }
    if (_editor.readOnly) {
      _connection?.close();
      _connection = null;
    }
  }

  void _focusChanged() {
    if (_focus.hasFocus) {
      _attach();
    } else {
      _connection?.close();
      _connection = null;
      _completions = const [];
    }
    _repaint();
  }

  void _attach() {
    if (_editor.readOnly) return;
    _connection ??= TextInput.attach(
      this,
      const TextInputConfiguration(
        inputType: TextInputType.multiline,
        inputAction: TextInputAction.newline,
        autocorrect: false,
        enableSuggestions: false,
        smartDashesType: SmartDashesType.disabled,
        smartQuotesType: SmartQuotesType.disabled,
      ),
    );
    _syncIme();
    _connection!.show();
  }

  void _scheduleAttach() {
    if (_attachScheduled || !mounted || _editor.readOnly) return;
    if (!_focus.hasFocus) return;
    _attachScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _attachScheduled = false;
      if (!mounted || _editor.readOnly) return;
      if (_focus.hasFocus) _attach();
    });
  }

  void _syncIme() {
    if (_receiving) return;
    _ime = TextEditingValue(
      text: _editor.text,
      selection: TextSelection(
        baseOffset: _editor.selection.anchor,
        extentOffset: _editor.selection.extent,
      ),
    );
    _connection?.setEditingState(_ime);
  }

  void _onChange() {
    _preview.hide();
    _syncHints();
    _syncIme();
    final line = _editor.buffer.positionAt(_editor.selection.extent).line;
    for (final region in _foldRegions()) {
      if (region.startLine < line && line <= region.endLine) {
        _collapsedFolds.remove(region.startLine);
      }
    }
    _repaint();
    _scheduleReveal();
    _completionTimer?.cancel();
    _completionTimer = Timer(
      const Duration(milliseconds: 35),
      _updateCompletions,
    );
  }

  void _updateCompletions({bool explicit = false}) {
    if (!mounted || !_focus.hasFocus || widget.language == null) return;
    final scope = _editing.scopeAtCaret(_editor, widget.language);
    final protected =
        scope == 'string' ||
        scope == 'comment' ||
        (_ime.composing.isValid && !_ime.composing.isCollapsed);
    if (protected || !_editor.selection.isCollapsed || _editor.readOnly) {
      setState(() => _completions = const []);
      return;
    }
    final index = widget.session.completionIndex;
    final before = _editor.text.substring(0, _editor.selection.extent);
    final word = RegExp(
      r'(?<![\w$.])[A-Za-z_$][\w$]*$',
    ).firstMatch(before)?.group(0);
    final suggestions = index == null
        ? (widget.language!.id == 'dart'
                  ? ProjectCompletionIndex.dartArgumentSuggestions(
                      source: _editor.text,
                      offset: _editor.selection.extent,
                    )
                  : null) ??
              ProjectCompletionIndex.snippetSuggestions(
                prefix: word ?? '',
                language: widget.language!.id,
                snippets: widget.language!.snippets,
              ).take(12).toList()
        : index.suggest(
            source: _editor.text,
            offset: _editor.selection.extent,
            language: widget.language!.id,
            snippets: widget.language!.snippets,
            document: _editor,
            explicit: explicit,
          );
    setState(() {
      _completions = suggestions;
      _completionSelection = 0;
    });
    if (suggestions.isEmpty &&
        index != null &&
        index.refreshing &&
        RegExp(
          r'\.([A-Za-z_$][\w$]*)?$',
        ).hasMatch(_editor.text.substring(0, _editor.selection.extent))) {
      _completionTimer = Timer(
        const Duration(milliseconds: 350),
        _updateCompletions,
      );
    }
  }

  void _acceptCompletion(CompletionSymbol item) {
    final cursor = _editor.selection.extent;
    final before = _editor.text.substring(0, cursor);
    final prefix = item.replacementLength != null
        ? before.substring(
            before.length - item.replacementLength!.clamp(0, before.length),
          )
        : RegExp(r'[A-Za-z_$][\w$]*$').firstMatch(before)?.group(0) ?? '';
    _editor.select(cursor - prefix.length, cursor);
    final existingCall =
        widget.language?.id == 'dart' &&
        item.callable &&
        item.insertText.isEmpty &&
        _editor.text.substring(cursor).startsWith('(');
    var insertion = existingCall
        ? item.name
        : item.insertText.isNotEmpty
        ? item.insertText
        : item.callable
        ? '${item.name}()'
        : item.name;
    if (item.kind == CompletionKind.snippet) {
      final line = _editor.buffer.getLine(
        _editor.buffer.positionAt(cursor).line,
      );
      final indent = RegExp(r'^[ \t]*').firstMatch(line)!.group(0)!;
      insertion = insertion.replaceAll('\n', '\n$indent');
    }
    _editor.replaceSelection(insertion);
    if (item.callable && (existingCall || item.signature != '${item.name}()')) {
      final inside = cursor - prefix.length + item.name.length + 1;
      _editor.select(inside, inside);
    }
    setState(() => _completions = const []);
  }

  // Search selection can arrive before a newly opened editor is laid out.
  List<Widget> _colorSwatches(List<int> lines, double viewportWidth) {
    _colorRects.clear();
    final widgets = <Widget>[];
    final scrollY = _scroll.hasClients ? _scroll.offset : 0.0;
    final scrollX = _horizontal.hasClients ? _horizontal.offset : 0.0;
    final hexPattern = RegExp(
      r'(?<![\w#])#(?:[0-9a-fA-F]{8}|[0-9a-fA-F]{6}|[0-9a-fA-F]{4}|[0-9a-fA-F]{3})(?![\w-])',
    );
    final start = (scrollY / _lineHeight).floor().clamp(0, lines.length);
    final end = ((scrollY + _height) / _lineHeight).ceil().clamp(
      0,
      lines.length,
    );
    for (var display = start; display < end; display++) {
      final line = lines[display];
      if (_isHintRow(lines,display)) continue;
      final raw = _editor.buffer.getLine(line);
      final matches = hexPattern.allMatches(raw).toList();
      if (matches.isEmpty) continue;
      final expanded = ExpandedLine(raw, _editor.tabSize);
      final painter = TextPainter(
        text: TextSpan(text: expanded.text, style: _style),
        textDirection: TextDirection.ltr,
      )..layout();
      var x = 64 + painter.width + 8 - scrollX;
      painter.dispose();
      final y = display * _lineHeight - scrollY + (_lineHeight - 16) / 2;
      for (final match in matches) {
        final hex = match.group(0)!;
        final rect = Rect.fromLTWH(x, y, 16, 16);
        x += 22;
        if (rect.left < 64 ||
            rect.right > viewportWidth ||
            rect.top < 0 ||
            rect.bottom > _height) {
          continue;
        }
        _colorRects.add(rect);
        final offset = _editor.buffer.offsetAt(TextPoint(line, match.start));
        widgets.add(
          Positioned(
            left: rect.left,
            top: rect.top,
            width: rect.width,
            height: rect.height,
            child: Tooltip(
              message:
                  '$hex · ${_editor.readOnly ? 'Color preview' : 'Change color'}',
              child: GestureDetector(
                onTap: () async {
                  if (_editor.readOnly) return;
                  final editor = _editor;
                  final chosen = await showDialog<String>(
                    context: context,
                    builder: (_) => HexColorPicker(hex: hex),
                  );
                  if (!mounted ||
                      chosen == null ||
                      editor != _editor ||
                      editor.readOnly) {
                    return;
                  }
                  if (offset + hex.length > editor.text.length ||
                      editor.text.substring(offset, offset + hex.length) !=
                          hex) {
                    return;
                  }
                  editor.select(offset, offset + hex.length);
                  editor.replaceSelection(chosen);
                  _focus.requestFocus();
                },
                child: Container(
                  decoration: BoxDecoration(
                    color: parseHexColor(hex),
                    borderRadius: BorderRadius.circular(3),
                    border: Border.all(
                      color: Color(widget.session.theme.color('muted')),
                      width: 1,
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      }
    }
    return widgets;
  }

  bool _isHintRow(List<int> lines,int i) =>
      i >= 0 && i+1 < lines.length && lines[i] == lines[i+1];

  (String,String)? _savedFile() {
    final doc = widget.session.documents.active;
    final uri = doc?.uri;
    if (doc == null || doc.editor != _editor || uri == null ||
        uri.scheme != 'file' || !supportsCallHints(uri.path) || doc.dirty) {
      return null;
    }
    for (final root in widget.session.workspaceRoots) {
      if (root.scheme != 'file' || root.authority != uri.authority) continue;
      final base = root.path.endsWith('/') ? root.path : '${root.path}/';
      if (!uri.path.startsWith(base)) continue;
      final path = uri.pathSegments.skip(root.pathSegments.where((p) => p.isNotEmpty).length).join('/');
      return (root.toFilePath(),path);
    }
    return null;
  }

  void _syncHints({bool refresh = false}) {
    final file = _savedFile();
    if (!refresh && file == _hintFile) return;
    final request = ++_hintRequest;
    _hintTimer?.cancel();
    if (file != _hintFile) {
      _hintFile = file;
      _hints = const {};
      _visibleRevision = -1;
    }
    if (file == null) return;
    _hintTimer = Timer(const Duration(milliseconds:250),() async {
      try {
        final hints = await editorCallers(file.$1,file.$2);
        if (!mounted || request != _hintRequest || file != _savedFile()) return;
        // Keep the first visible source line anchored when a background
        // refresh inserts rows above it, even if the cursor is off screen.
        final regions = _foldRegions();
        final before = _visibleLines(regions);
        final offset = _scroll.hasClients ? _scroll.offset : 0.0;
        final top = (offset/_lineHeight).floor().clamp(0,before.length-1);
        final anchor = before[top];
        final oldRow = _displayLine(anchor,before,regions);
        setState(() {
          _hints = hints;
          _visibleRevision = -1;
        });
        final shift = _displayLine(anchor,_visibleLines(regions),regions)-oldRow;
        if (offset > 0 && shift != 0) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted || request != _hintRequest || !_scroll.hasClients ||
                _scroll.offset != offset) {
              return;
            }
            _scroll.jumpTo((offset+shift*_lineHeight).clamp(0,_scroll.position.maxScrollExtent));
          });
        }
      } catch (_) {
        // The workspace may have been closed while indexing.
      }
    });
  }

  Widget _hintWidget(List<EditorCall> calls,double top,int line) {
    final ru = Localizations.localeOf(context).languageCode == 'ru';
    final label = callSummary(calls, ru);
    final names = calls.take(12).map((c) => c.caller).toSet().take(3).join(', ');
    final color = Color(widget.session.theme.color('muted'));
    return Positioned(
      left:64,right:8,top:top,height:_lineHeight,
      child: MouseRegion(
        cursor:SystemMouseCursors.click,
        child: GestureDetector(
          behavior:HitTestBehavior.opaque,
          onTap:() => _showCallers(calls, browse:true),
          onLongPress:() => _showCallers(calls),
          child:Row(children:[
            Icon(Icons.call_received,size:_fontSize*.9,color:color),
            const SizedBox(width:5),
            Flexible(child:LayoutBuilder(builder:(_,bounds)=>Text(
              bounds.maxWidth<360 ? label : '$label  ·  $names',maxLines:1,
              overflow:TextOverflow.ellipsis,
              style:TextStyle(fontSize:_fontSize*.82,color:color)))),
            Tooltip(message:_treeLabel,child:GestureDetector(
              behavior:HitTestBehavior.opaque,
              onTap:() {
                final name = calls.first.target.split('.').last;
                final col = RegExp(r'[a-zA-Z_$][\w$]*')
                    .allMatches(_editor.buffer.getLine(line))
                    .where((m) => m[0] == name).firstOrNull?.start;
                if (col != null) {
                  _lookup(usages:false,tree:true,offset:_editor.buffer.offsetAt(TextPoint(line,col)));
                }
              },
              child:SizedBox(width:38,child:Icon(Icons.account_tree_outlined,size:_fontSize,color:color)),
            )),
          ]),
        ),
      ),
    );
  }

  Future<void> _showCallers(List<EditorCall> calls, {bool browse = false}) async {
    final file = _hintFile;
    if (file == null || calls.isEmpty) return;
    if (_isTouchPlatform) _hideKeyboard();
    final call = calls.length == 1 && !browse
        ? calls.first
        : await showCallersSheet(context, file.$1, file.$2, calls);
    if (!mounted || call == null || file != _savedFile()) return;
    final originLine = _hints.entries.where((e) =>
        identical(e.value, calls) || e.value.contains(call)).firstOrNull?.key;
    if (originLine == null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(
        Localizations.localeOf(context).languageCode == 'ru'
            ? 'Список вызовов изменился. Откройте его снова.'
            : 'Call sites changed. Reopen the list.',
      )));
      return;
    }
    final uri = Uri.directory(file.$1).resolveUri(Uri(pathSegments:call.path.split('/')));
    await widget.session.jumpToSource(uri,call.line,call.column,
        identifier:call.target.split('.').last, fromLine:originLine);
  }

  int _lookupId = 0;
  bool _definitionClick = false;
  bool get _definitionModifier => HardwareKeyboard.instance.isMetaPressed ||
      (defaultTargetPlatform != TargetPlatform.macOS && HardwareKeyboard.instance.isControlPressed);

  Future<void> _lookup({required bool usages,int? offset,bool rename = false,bool tree = false}) async {
    _preview.hide();
    if (tree && _isTouchPlatform) _hideKeyboard();
    final request = ++_lookupId;
    final file = _savedFile();
    void notice(String text) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(text)));
    }
    if (file == null) {
      notice('Save a supported source file in the workspace first.');
      return;
    }
    final controller = _editor;
    final revision = controller.revision;
    bool current() => mounted && request == _lookupId && _editor == controller &&
        revision == _editor.revision && file == _savedFile();
    final point = controller.buffer.positionAt(offset ?? controller.selection.extent);
    final text = controller.buffer.getLine(point.line);
    final match = RegExp(r'[a-zA-Z_$][\w$]*').allMatches(text)
        .where((m) => m.start <= point.column && point.column <= m.end).firstOrNull;
    if (match == null) {
      notice('Place the cursor on a symbol.');
      return;
    }
    final name = match[0]!;
    if (rename) {
      final session = widget.session;
      final count = await showDialog<int>(
        context:context,barrierDismissible:false,
        builder:(_) => RenameSymbolDialog(session:session,root:file.$1,path:file.$2,
            line:point.line,column:match.start,name:name),
      );
      if (mounted && count != null) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content:Text('Renamed $count occurrences'),
          action:SnackBarAction(label:'Undo',onPressed:() => _undoRename()),
        ));
      }
      return;
    }
    try {
      final results = await editorLocations(file.$1,file.$2,name,point.line,match.start,
          usages:usages);
      if (!mounted || !current()) return;
      if (results.isEmpty) {
        notice('No indexed ${usages ? "usages" : "definition"} for $name.');
        return;
      }
      final SymbolLocation? result = tree ? await showCallTree(context,file.$1,results) : !usages && results.length == 1 ? results.first :
          await showModalBottomSheet<SymbolLocation>(
            context:context,
            builder:(context) => SafeArea(child:Column(mainAxisSize:MainAxisSize.min,children:[
              ListTile(title:Text('${usages ? "Usages" : "Definitions"} of $name · ${results.length}')),
              Flexible(child:ListView.builder(
                shrinkWrap:true,itemCount:results.length,
                itemBuilder:(context,i) {
                  final item = results[i];
                  return ListTile(
                    title:Text(item.label),
                    subtitle:Text('${item.path}:${item.line+1}${item.column < 0 ? "" : ":${item.column+1}"}'),
                    onTap:() => Navigator.pop(context,item),
                  );
                },
              )),
            ])),
          );
      if (result == null || !current()) return;
      final uri = Uri.directory(file.$1).resolveUri(Uri(pathSegments:result.path.split('/')));
      await widget.session.jumpToSource(uri,result.line,result.column,
          identifier:tree ? result.label.split('.').last : name,
          fromLine:tree ? point.line : null);
    } catch (error) {
      if (current()) notice('Navigation failed: $error');
    }
  }

  Future<void> _undoRename() async {
    try {
      await widget.session.undoRename();
    } catch (error) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('$error')));
    }
  }

  void _scheduleReveal() {
    if (_revealScheduled) return;
    _revealScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _revealScheduled = false;
      if (mounted) _ensureVisible();
    });
  }

  void _ensureVisible() {
    if (!_scroll.hasClients) return;
    final point = _editor.buffer.positionAt(_editor.selection.extent);
    final regions = _foldRegions();
    final visible = _visibleLines(regions);
    final y = _displayLine(point.line, visible, regions) * _lineHeight;
    final offset = _scroll.offset;
    if (y < offset) {
      final margin = _hints.containsKey(point.line) ? _lineHeight : 0;
      _scroll.jumpTo((y-margin).clamp(0, _scroll.position.maxScrollExtent));
    } else if (y + _lineHeight > offset + _height) {
      _scroll.jumpTo(
        (y + _lineHeight - _height).clamp(0, _scroll.position.maxScrollExtent),
      );
    }
  }

  EditorController? _foldSource;
  LanguageDefinition? _foldLanguage;
  int _foldRevision = -1;
  List<FoldingRegion> _cachedRegions = const [];
  List<int> _cachedVisible = const [];
  Set<int> _visibleCollapsed = {};
  int _visibleRevision = -1;

  List<FoldingRegion> _foldRegions() {
    if (_foldSource == _editor &&
        _foldRevision == _editor.revision &&
        _foldLanguage == widget.language) {
      return _cachedRegions;
    }
    _foldSource = _editor;
    _foldRevision = _editor.revision;
    _foldLanguage = widget.language;
    _visibleRevision = -1;
    final lines = [
      for (var line = 0; line < _editor.buffer.lineCount; line++)
        _editor.buffer.getLine(line),
    ];
    return _cachedRegions =
        {'typescript', 'javascript'}.contains(widget.language?.id)
        ? scriptFoldingRegions(lines)
        : foldingRegionsForLines(lines);
  }

  List<int> _visibleLines(List<FoldingRegion> regions) {
    if (_visibleRevision == _foldRevision &&
        _visibleCollapsed.length == _collapsedFolds.length &&
        _visibleCollapsed.containsAll(_collapsedFolds)) {
      return _cachedVisible;
    }
    _visibleRevision = _foldRevision;
    _visibleCollapsed = {..._collapsedFolds};
    final collapsed = {
      for (final region in regions)
        if (_collapsedFolds.contains(region.startLine))
          region.startLine: region,
    };
    final lines = <int>[];
    for (var line = 0; line < _editor.buffer.lineCount;) {
      if (_hints.containsKey(line)) lines.add(line);
      lines.add(line);
      final region = collapsed[line];
      line = region == null ? line + 1 : region.endLine + 1;
    }
    return _cachedVisible = lines;
  }

  int _displayLine(
    int sourceLine,
    List<int> visible,
    List<FoldingRegion> regions,
  ) {
    var low = 0, high = visible.length;
    while (low < high) {
      final middle = (low + high) ~/ 2;
      if (visible[middle] < sourceLine) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    if (low < visible.length && visible[low] == sourceLine) {
      return _isHintRow(visible,low) ? low+1 : low;
    }
    for (final region in regions) {
      if (_collapsedFolds.contains(region.startLine) &&
          sourceLine > region.startLine &&
          sourceLine <= region.endLine) {
        return visible.lastIndexOf(region.startLine).clamp(0, visible.length - 1);
      }
    }
    return 0;
  }

  void _toggleFold(Offset point) {
    final regions = _foldRegions();
    final visible = _visibleLines(regions);
    final display =
        ((point.dy + (_scroll.hasClients ? _scroll.offset : 0)) / _lineHeight)
            .floor()
            .clamp(0, visible.length - 1);
    if (_isHintRow(visible,display)) return;
    final line = visible[display];
    final region = regions.where((item) => item.startLine == line).firstOrNull;
    if (region == null) return;
    setState(() {
      if (!_collapsedFolds.add(line)) _collapsedFolds.remove(line);
      if (_collapsedFolds.contains(line)) {
        final current = _editor.buffer
            .positionAt(_editor.selection.extent)
            .line;
        if (current > line && current <= region.endLine) {
          final offset = _editor.buffer.offsetAt(
            TextPoint(line, _editor.buffer.getLine(line).length),
          );
          _editor.select(offset, offset);
        }
      }
    });
  }

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final keys = HardwareKeyboard.instance;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.f2) {
      if (event is KeyDownEvent) unawaited(_lookup(usages:false,rename:true));
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.f12) {
      if (event is KeyDownEvent) unawaited(_lookup(usages:keys.isShiftPressed));
      return KeyEventResult.handled;
    }
    if ((keys.isMetaPressed && (key == LogicalKeyboardKey.bracketLeft ||
            key == LogicalKeyboardKey.bracketRight)) ||
        (defaultTargetPlatform != TargetPlatform.macOS && keys.isAltPressed && (key == LogicalKeyboardKey.arrowLeft ||
            key == LogicalKeyboardKey.arrowRight))) {
      if (event is KeyDownEvent) {
        unawaited(widget.session.goHistory(forward:key == LogicalKeyboardKey.bracketRight ||
            key == LogicalKeyboardKey.arrowRight));
      }
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.space &&
        HardwareKeyboard.instance.isControlPressed) {
      _updateCompletions(explicit: true);
      return KeyEventResult.handled;
    }
    if (_completions.isNotEmpty) {
      if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
        setState(() {
          _completionSelection =
              (_completionSelection + 1) % _completions.length;
        });
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
        setState(() {
          _completionSelection =
              (_completionSelection - 1) % _completions.length;
        });
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.enter ||
          event.logicalKey == LogicalKeyboardKey.tab) {
        _acceptCompletion(_completions[_completionSelection]);
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.escape) {
        setState(() => _completions = const []);
        return KeyEventResult.handled;
      }
    } else if (event.logicalKey == LogicalKeyboardKey.escape &&
        _focus.hasFocus) {
      if (_connection != null) _hideKeyboard();
      unawaited(widget.session.run('file.close'));
      return KeyEventResult.handled;
    }
    final command = widget.session.keys.resolve(keyChord(event));
    if (command != null) {
      unawaited(widget.session.run(command));
      return KeyEventResult.handled;
    }
    // On Windows a custom TextInputClient can lose the WM_CHAR redispatch
    // after Flutter focus/overlay changes. Handle printable physical keys here;
    // composed input continues through updateEditingValue.
    final character = event.character;
    final keyboard = HardwareKeyboard.instance;
    if (defaultTargetPlatform == TargetPlatform.windows &&
        !keyboard.isControlPressed &&
        !keyboard.isMetaPressed &&
        !keyboard.isAltPressed &&
        character != null &&
        character.isNotEmpty &&
        !character.runes.any((rune) => rune < 0x20 || rune == 0x7f)) {
      _editing.type(_editor, widget.language, character);
      return KeyEventResult.handled;
    }
    // Printable text is delivered only by IME (avoids duplicate text events).
    return KeyEventResult.ignored;
  }

  void _queuePreview(Offset local,Offset global,{bool touch=false}) {
    _preview.schedule(context,global,touch:touch,resolve:() async {
      final file = _savedFile();
      if (file == null || local.dx < 60) return null;
      final point = _editor.buffer.positionAt(_offsetAt(local));
      final line = _editor.buffer.getLine(point.line);
      final match = RegExp(r'[a-zA-Z_$][\w$]*').allMatches(line)
          .where((m) => m.start <= point.column && point.column < m.end).firstOrNull;
      if (match == null) return null;
      final results = await editorLocations(file.$1,file.$2,match[0]!,point.line,
          match.start,usages:false);
      if (!mounted || file != _savedFile() || results.length != 1) return null;
      return (file.$1,results.single);
    });
  }

  int _offsetAt(Offset point) {
    final regions = _foldRegions();
    final visible = _visibleLines(regions);
    final displayLine =
        ((point.dy + (_scroll.hasClients ? _scroll.offset : 0)) / _lineHeight)
            .floor()
            .clamp(0, visible.length - 1);
    final line = visible[displayLine];
    final raw = _editor.buffer.getLine(line);
    final expanded = ExpandedLine(raw, _editor.tabSize);
    final painter = TextPainter(
      text: TextSpan(text: expanded.text, style: _style),
      textDirection: TextDirection.ltr,
    )..layout();
    final display = painter
        .getPositionForOffset(
          Offset(
            math.max(
              0,
              point.dx - 64 + (_horizontal.hasClients ? _horizontal.offset : 0),
            ),
            0,
          ),
        )
        .offset;
    painter.dispose();
    return _editor.buffer.offsetAt(
      TextPoint(line, expanded.rawOffset(display)),
    );
  }

  void _select(int start, int end) => _editor.select(start, end);
  void _tap(Offset position) {
    if (_android && position.dx < 60) {
      _toggleFold(position);
      return;
    }
    _focus.requestFocus();
    _attach();
    if (position.dx < 60) {
      _toggleFold(position);
      return;
    }
    final offset = _offsetAt(position);
    _select(
      HardwareKeyboard.instance.isShiftPressed
          ? _editor.selection.anchor
          : offset,
      offset,
    );
  }

  void _word(Offset point) {
    if (_android && point.dx < 60) return;
    _focus.requestFocus();
    _attach();
    final offset = _offsetAt(point);
    final text = _editor.text;
    var start = offset, end = offset;
    final word = RegExp(r'[\w\u0080-\uFFFF]');
    while (start > 0 && word.hasMatch(text[start - 1])) {
      start--;
    }
    while (end < text.length && word.hasMatch(text[end])) {
      end++;
    }
    _select(start, end);
    _dragAnchor = start;
  }

  Future<void> _context(Offset global,Offset local) async {
    final offset = _offsetAt(local);
    final controller = _editor;
    final overlay =
        Overlay.of(context).context.findRenderObject()! as RenderBox;
    final action = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
        global & Size.zero,
        Offset.zero & overlay.size,
      ),
      items: [
        for (final diagnostic in _namingDecorations.where(
          (d) =>
              d.start <= _editor.selection.extent &&
              d.end >= _editor.selection.extent,
        ))
          PopupMenuItem<String>(
            enabled: false,
            child: Text(diagnostic.message ?? 'Naming convention'),
          ),
        for (final entry in {
          if (_hints.containsKey(_editor.buffer.positionAt(offset).line))
            'callers': Localizations.localeOf(context).languageCode == 'ru'
                ? 'Места вызова' : 'Show callers',
          'tree':_treeLabel,
          'definition':'Go to Definition',
          'usages':'Find All Usages',
          'rename':'Rename Symbol…',
          if (widget.session.canUndoRename) 'undoRename':'Undo Project Rename',
          'editor.copy': 'Copy',
          'editor.cut': 'Cut',
          'editor.paste': 'Paste',
          'editor.selectAll': 'Select all',
          if (!_editor.readOnly && _editing.canComment(widget.language))
            'editor.toggleComment': 'Toggle comment',
          if (widget.language?.id == 'dart' &&
              FlutterWidgetActions().canWrap(_editor))
            for (final wrapper in FlutterWidgetActions.wrappers)
              'editor.flutter.wrap$wrapper': 'Wrap with $wrapper',
          if (widget.language?.id == 'dart' &&
              FlutterWidgetActions().canUnwrap(_editor))
            'editor.flutter.unwrap': 'Remove widget wrapper',
        }.entries)
          PopupMenuItem(value: entry.key, child: Text(entry.value)),
      ],
    );
    if (!mounted || controller != _editor) return;
    if (action == 'tree') {
      await _lookup(usages:false,tree:true,offset:offset);
    } else if (action == 'callers') {
      final calls = _hints[_editor.buffer.positionAt(offset).line];
      if (calls != null) await _showCallers(calls, browse: true);
    } else if (action == 'rename') {
      await _lookup(usages:false,rename:true,offset:offset);
    } else if (action == 'undoRename') {
      await _undoRename();
    } else if (action == 'definition' || action == 'usages') {
      await _lookup(usages:action == 'usages',offset:offset);
    } else if (action != null) {
      await widget.session.run(action);
    }
  }

  void _hideKeyboard() {
    // Unfocus first so connectionClosed does not re-attach IME.
    _focus.unfocus();
    _connection?.close();
    _connection = null;
    SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
    _repaint();
  }

  bool get _isTouchPlatform =>
      defaultTargetPlatform == TargetPlatform.iOS ||
      defaultTargetPlatform == TargetPlatform.android;

  Widget _keyboardDismissBar() {
    final theme = widget.session.theme;
    final calls = _hints[_editor.buffer.positionAt(_editor.selection.extent).line];
    final navigation = <Widget>[
      IconButton(
        tooltip:'Go to Definition',
        visualDensity:VisualDensity.compact,
        onPressed:() => _lookup(usages:false),
        icon:const Icon(Icons.open_in_new,size:19),
      ),
      IconButton(
        tooltip:'Rename Symbol',
        visualDensity:VisualDensity.compact,
        onPressed:() => _lookup(usages:false,rename:true),
        icon:const Icon(Icons.drive_file_rename_outline,size:19),
      ),
      IconButton(
        tooltip:'Find All Usages',
        visualDensity:VisualDensity.compact,
        onPressed:() => _lookup(usages:true),
        icon:const Icon(Icons.manage_search,size:21),
      ),
    ];
    return Material(
      color: Color(theme.color('panel')),
      elevation: 2,
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: Border(top: BorderSide(color: Color(theme.color('border')))),
        ),
        child: SafeArea(
          top: false,
          minimum: EdgeInsets.zero,
          child: SizedBox(
            height: 40,
            child: Row(
              children: [
                if (_android)
                  Expanded(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      primary: false,
                      child: Row(
                        children: [
                          IconButton(
                            tooltip:_treeLabel,
                            icon:const Icon(Icons.account_tree_outlined,size:19),
                            onPressed:() => _lookup(usages:false,tree:true),
                          ),
                          if (calls != null)
                            TextButton.icon(
                              onPressed: () => _showCallers(calls, browse: true),
                              icon: const Icon(Icons.call_received, size: 17),
                              label: Text(callSummary(calls, Localizations.localeOf(context).languageCode == 'ru')),
                            ),
                          IconButton(
                            tooltip: 'Indent',
                            onPressed: _editor.selection.isCollapsed
                                ? () => _editor.replaceSelection(
                                    _editor.insertSpaces ? ' ' * _editor.tabSize : '\t',
                                  )
                                : null,
                            icon: const Icon(Icons.keyboard_tab, size: 20),
                          ),
                          for (final symbol in const ['{', '}', '(', ')', '[', ']', ';', '=', '<', '>', '/', '_'])
                            TextButton(
                              style: TextButton.styleFrom(
                                minimumSize: const Size(40, 40),
                                padding: EdgeInsets.zero,
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              ),
                              onPressed: () => _editing.type(_editor, widget.language, symbol),
                              child: Text(symbol, style: const TextStyle(fontFamily: 'monospace', fontSize: 17)),
                            ),
                          ...navigation,
                        ],
                      ),
                    ),
                  )
                else ...[
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      'Клавиатура',
                      overflow:TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: Color(theme.color('muted')),
                      ),
                    ),
                  ),
                  const Spacer(),
                  ...navigation,
                ],
                IconButton(
                  tooltip: 'Скрыть клавиатуру',
                  visualDensity: VisualDensity.compact,
                  onPressed: _hideKeyboard,
                  icon: Icon(
                    Icons.keyboard_hide_outlined,
                    size: 22,
                    color: Color(theme.color('foreground')),
                  ),
                ),
                const SizedBox(width: 4),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    _scheduleNaming();
    final keyboardVisible = MediaQuery.viewInsetsOf(context).bottom > 0;
    final showDismiss =
        _isTouchPlatform &&
        !_editor.readOnly &&
        _focus.hasFocus &&
        (_android
            ? View.of(context).viewInsets.bottom > 0
            : keyboardVisible || _connection != null);
    final editor = LayoutBuilder(
      builder: (context, constraints) {
        _height = constraints.maxHeight;
        final foldRegions = _foldRegions();
        _collapsedFolds.retainAll(
          foldRegions.map((region) => region.startLine),
        );
        final visibleLines = _visibleLines(foldRegions);
        final totalHeight = math.max(
          _height,
          visibleLines.length * _lineHeight + 32,
        );
        // Width is measured from visible lines only, with a useful horizontal runway.
        final viewport = EditorViewport(
          scrollOffset: _scroll.hasClients ? _scroll.offset : 0,
          height: _height,
          lineHeight: _lineHeight,
        );
        var width = constraints.maxWidth;
        for (
          var i = viewport.firstLine(visibleLines.length);
          i < viewport.endLine(visibleLines.length);
          i++
        ) {
          final line = visibleLines[i];
          width = math.max(
            width,
            ExpandedLine(
                      _editor.buffer.getLine(line),
                      _editor.tabSize,
                    ).text.length *
                    _fontSize +
                100,
          );
        }
        return Semantics(
          label: 'Code editor',
          textField: true,
          readOnly: _editor.readOnly,
          child: Focus(
            focusNode: _focus,
            onKeyEvent: _key,
            child: MouseRegion(
              cursor: SystemMouseCursors.text,
              onHover:(e) => _queuePreview(e.localPosition,e.position),
              onExit:(_) => _preview.hide(),
              child: Listener(
                onPointerDown: (e) {
                  _preview.hide();
                  _definitionClick = false;
                  final row = ((e.localPosition.dy+viewport.scrollOffset)/_lineHeight).floor();
                  if (_isHintRow(visibleLines,row)) {
                    _dragAnchor = null;
                    return;
                  }
                  if (e.kind == PointerDeviceKind.mouse &&
                      e.buttons == kPrimaryMouseButton) {
                    if (_definitionModifier && e.localPosition.dx >= 60) {
                      _dragAnchor = null;
                      _definitionClick = true;
                      _focus.requestFocus();
                      return;
                    }
                    if (_colorRects.any(
                      (rect) => rect.contains(e.localPosition),
                    )) {
                      _dragAnchor = null;
                      return;
                    }
                    if (!_android || e.localPosition.dx >= 60) _focus.requestFocus();
                    if (e.localPosition.dx < 60) {
                      _dragAnchor = null;
                      return;
                    }
                    _dragAnchor = _offsetAt(e.localPosition);
                    _select(
                      HardwareKeyboard.instance.isShiftPressed
                          ? _editor.selection.anchor
                          : _dragAnchor!,
                      _dragAnchor!,
                    );
                  }
                },
                onPointerMove: (e) {
                  if (e.kind == PointerDeviceKind.mouse &&
                      e.buttons == kPrimaryMouseButton &&
                      _dragAnchor != null) {
                    _select(_dragAnchor!, _offsetAt(e.localPosition));
                  }
                },
                onPointerUp: (_) {
                  _dragAnchor = null;
                },
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTapUp: (e) {
                    if (_definitionClick) {
                      final offset = _offsetAt(e.localPosition);
                      _select(offset,offset);
                      unawaited(_lookup(usages:false,offset:offset));
                    } else {
                      _tap(e.localPosition);
                    }
                  },
                  onDoubleTapDown: (e) => _word(e.localPosition),
                  onSecondaryTapUp: (e) => _context(e.globalPosition,e.localPosition),
                  onLongPressStart: (e) => _word(e.localPosition),
                  onLongPressMoveUpdate: (e) => _select(
                    _dragAnchor ?? _editor.selection.anchor,
                    _offsetAt(e.localPosition),
                  ),
                  onLongPressEnd: (e) {
                    _queuePreview(e.localPosition,e.globalPosition,touch:true);
                    _dragAnchor = null;
                  },
                  child: Stack(
                    children: [
                      Scrollbar(
                        controller: _horizontal,
                        thumbVisibility: !_android,
                        notificationPredicate: (n) =>
                            n.metrics.axis == Axis.horizontal,
                        child: Scrollbar(
                          controller: _scroll,
                          thumbVisibility: !_android,
                          notificationPredicate: (n) =>
                              n.metrics.axis == Axis.vertical,
                          child: SingleChildScrollView(
                            controller: _scroll,
                            child: SingleChildScrollView(
                              controller: _horizontal,
                              scrollDirection: Axis.horizontal,
                              child: SizedBox(
                                width: width,
                                height: totalHeight,
                              ),
                            ),
                          ),
                        ),
                      ),
                      Positioned.fill(
                        child: IgnorePointer(
                          child: RepaintBoundary(
                            child: CustomPaint(
                              painter: CodePainter(
                                editor: _editor,
                                namingDecorations: _namingDecorations,
                                layouts: _layouts,
                                syntax: _syntax,
                                language: widget.language,
                                theme: widget.session.theme,
                                style: _style,
                                scrollY: _scroll.hasClients
                                    ? _scroll.offset
                                    : 0,
                                scrollX: _horizontal.hasClients
                                    ? _horizontal.offset
                                    : 0,
                                lineHeight: _lineHeight,
                                focused: _focus.hasFocus,
                                highlightLine: !_android || showDismiss,
                                composing: _ime.composing,
                                visibleLines: visibleLines,
                                foldRegions: foldRegions,
                                collapsedFolds: _collapsedFolds,
                              ),
                            ),
                          ),
                        ),
                      ),
                      ..._colorSwatches(visibleLines, constraints.maxWidth),
                      for (var i = viewport.firstLine(visibleLines.length);
                          i < viewport.endLine(visibleLines.length); i++)
                        if (_isHintRow(visibleLines,i))
                          _hintWidget(_hints[visibleLines[i]]!,i*_lineHeight-viewport.scrollOffset,visibleLines[i]),
                      if (_completions.isNotEmpty)
                        _completionPopup(constraints.maxWidth),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
    if (!_android && !showDismiss) return editor;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(child: editor),
        if (showDismiss) _keyboardDismissBar(),
      ],
    );
  }

  Widget _completionPopup(double maxWidth) {
    final point = _editor.buffer.positionAt(_editor.selection.extent);
    final regions = _foldRegions();
    final visible = _visibleLines(regions);
    final left =
        (64 +
                point.column * _fontSize * 0.62 -
                (_horizontal.hasClients ? _horizontal.offset : 0))
            .clamp(8.0, math.max(8.0, maxWidth - 330))
            .toDouble();
    final top =
        ((_displayLine(point.line, visible, regions) + 1) * _lineHeight -
                (_scroll.hasClients ? _scroll.offset : 0))
            .clamp(4.0, math.max(4.0, _height - 260))
            .toDouble();
    return Positioned(
      left: left,
      top: top,
      width: math.min(330, maxWidth - 16),
      child: Material(
        elevation: 8,
        color: Color(widget.session.theme.color('panel')),
        shape: RoundedRectangleBorder(
          side: BorderSide(color: Color(widget.session.theme.color('border'))),
          borderRadius: BorderRadius.circular(6),
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 240),
          child: ListView.builder(
            padding: const EdgeInsets.symmetric(vertical: 4),
            shrinkWrap: true,
            itemCount: _completions.length,
            itemBuilder: (_, index) {
              final item = _completions[index];
              return ListTile(
                dense: true,
                selected: index == _completionSelection,
                leading: Icon(switch (item.kind) {
                  CompletionKind.method => Icons.functions,
                  CompletionKind.variable => Icons.data_object,
                  CompletionKind.field => Icons.view_headline_outlined,
                  CompletionKind.property => Icons.tune,
                  CompletionKind.constant => Icons.lock_outline,
                  CompletionKind.snippet => Icons.code,
                }, size: 17),
                title: Text(item.signature, maxLines: 1),
                subtitle: Text(
                  item.documentation.isEmpty
                      ? [
                          item.owner,
                          item.path,
                        ].where((value) => value.isNotEmpty).join(' · ')
                      : item.documentation,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                onTap: () => _acceptCompletion(item),
              );
            },
          ),
        ),
      ),
    );
  }

  @override
  TextEditingValue get currentTextEditingValue => _ime;
  @override
  AutofillScope? get currentAutofillScope => null;
  @override
  void updateEditingValue(TextEditingValue value) {
    if (_editor.readOnly) {
      _syncIme();
      return;
    }
    _receiving = true;
    var assisted = false;
    try {
      final old = _editor.text;
      final composing =
          (value.composing.isValid && !value.composing.isCollapsed) ||
          (_ime.composing.isValid && !_ime.composing.isCollapsed);
      if (old != value.text) {
        var start = 0;
        while (start < old.length &&
            start < value.text.length &&
            old.codeUnitAt(start) == value.text.codeUnitAt(start)) {
          start++;
        }
        var a = old.length, b = value.text.length;
        while (a > start &&
            b > start &&
            old.codeUnitAt(a - 1) == value.text.codeUnitAt(b - 1)) {
          a--;
          b--;
        }
        // Prefer the actual selection when repeated delimiters make a diff ambiguous.
        final prior = _editor.selection;
        final insertedLength =
            value.text.length - old.length + prior.end - prior.start;
        if (!composing &&
            insertedLength >= 0 &&
            value.text.length >= prior.start + insertedLength &&
            old.substring(0, prior.start) ==
                value.text.substring(0, prior.start) &&
            old.substring(prior.end) ==
                value.text.substring(prior.start + insertedLength)) {
          start = prior.start;
          a = prior.end;
          b = prior.start + insertedLength;
        }
        // Apply the platform edit to the controller owned by this editor.
        final insertion = value.text.substring(start, b);
        final previous = _editor.selection;
        final typed =
            !composing &&
            insertion.length == 1 &&
            (previous.start == start && previous.end == a);
        final backspace =
            !composing &&
            insertion.isEmpty &&
            a == start + 1 &&
            previous.isCollapsed &&
            previous.end == a;
        if (backspace) {
          _editing.backspace(_editor, widget.language);
          assisted = true;
        } else {
          _editor.select(start, a);
          if (typed) {
            _editing.type(_editor, widget.language, insertion);
            assisted = true;
          } else {
            _editor.replaceSelection(insertion);
          }
        }
      }
      if (!assisted && value.selection.isValid) {
        _editor.select(
          value.selection.baseOffset,
          value.selection.extentOffset,
        );
      }
      _ime = value;
    } finally {
      _receiving = false;
    }
    if (assisted) _syncIme();
    _repaint();
  }

  @override
  void performAction(TextInputAction action) {
    if (action == TextInputAction.newline) {
      unawaited(widget.session.run('editor.newline'));
    }
  }

  @override
  bool onFocusReceived() {
    _focus.requestFocus();
    return true;
  }

  @override
  void connectionClosed() {
    _connection = null;
    if (_android) {
      _repaint();
      return;
    }
    _scheduleAttach();
  }

  @override
  void updateFloatingCursor(RawFloatingCursorPoint point) {}
  @override
  void showAutocorrectionPromptRect(int start, int end) {}
  @override
  void insertTextPlaceholder(Size size) {}
  @override
  void removeTextPlaceholder() {}
  @override
  void performPrivateCommand(String action, Map<String, dynamic> data) {}
  @override
  void showToolbar() {}
  @override
  void performSelector(String selectorName) {}
  @override
  void insertContent(KeyboardInsertedContent content) {}
  @override
  void didChangeInputControl(
    TextInputControl? oldControl,
    TextInputControl? newControl,
  ) {}
  @override
  void dispose() {
    _hintTimer?.cancel();
    _preview.hide();
    WidgetsBinding.instance.removeObserver(this);
    _graphSubscription?.cancel();
    _namingTimer?.cancel();
    _layouts.clear();
    _completionTimer?.cancel();
    _subscription?.cancel();
    _connection?.close();
    _focus.dispose();
    _scroll.dispose();
    _horizontal.dispose();
    super.dispose();
  }
}
