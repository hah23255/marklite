import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'dart:ui' show AppExitResponse;
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:file_selector/file_selector.dart' as fs;
import 'package:window_manager/window_manager.dart';
import 'package:re_editor/re_editor.dart';
import 'package:re_highlight/languages/markdown.dart';
import 'package:re_highlight/styles/atom-one-light.dart';
import 'package:re_highlight/styles/atom-one-dark.dart';
import 'package:url_launcher/url_launcher.dart';

/// ===== THEME PERSISTENCE SERVICE =====
class ThemeService {
  ThemeService._();
  static final ThemeService instance = ThemeService._();

  String get _home {
    if (Platform.isWindows) {
      return Platform.environment['USERPROFILE'] ?? '.';
    }
    return Platform.environment['HOME'] ?? '.';
  }

  String get _dirPath => '$_home${Platform.pathSeparator}.marklite';
  String get _filePath => '$_dirPath${Platform.pathSeparator}marklite.json';

  Future<ThemeMode> load() async {
    try {
      final file = File(_filePath);
      if (!await file.exists()) return ThemeMode.light;
      final raw = await file.readAsString();
      final data = json.decode(raw) as Map<String, dynamic>;
      final v = (data['theme'] as String?)?.toLowerCase();
      if (v == 'dark') return ThemeMode.dark;
      return ThemeMode.light;
    } catch (_) {
      // Corrupt or unreadable -> default
      return ThemeMode.light;
    }
  }

  Future<void> save(ThemeMode mode) async {
    try {
      final dir = Directory(_dirPath);
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      //final file = File(_filePath);
      final tmp = File('$_filePath.tmp');
      final payload = json.encode({'theme': mode == ThemeMode.dark ? 'dark' : 'light'});
      await tmp.writeAsString(payload);
      await tmp.rename(_filePath);
      // (Optional) set restrictive perms on Unix
      if (!Platform.isWindows) {
        // Best-effort; ignore errors on platforms without chmod
        try {
          // 600
          await Process.run('chmod', ['600', _filePath]);
        } catch (_) {}
      }
    } catch (_) {
      // Non-fatal: user still sees theme change in-session
    }
  }
}

/// ===== APP ENTRY =====
Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  await windowManager.ensureInitialized();

  // Load persisted theme before building the app
  final initialMode = await ThemeService.instance.load();

  runApp(MarkdownEditorApp(
    initialArgs: args,
    initialThemeMode: initialMode,
  ));
}

/// ===== APP WIDGET (STATEFUL: OWNS THE THEME) =====
class MarkdownEditorApp extends StatefulWidget {
  final List<String> initialArgs;
  final ThemeMode initialThemeMode;

  const MarkdownEditorApp({
    super.key,
    this.initialArgs = const [],
    this.initialThemeMode = ThemeMode.light,
  });

  @override
  State<MarkdownEditorApp> createState() => _MarkdownEditorAppState();
}

class _MarkdownEditorAppState extends State<MarkdownEditorApp> {
  late ThemeMode _mode;

  bool get _isDark => _mode == ThemeMode.dark;

  @override
  void initState() {
    super.initState();
    _mode = widget.initialThemeMode;
    // Reasonable initial size
    windowManager.setSize(const Size(900, 506));
  }

  Future<void> _toggleTheme() async {
    setState(() {
      _mode = _isDark ? ThemeMode.light : ThemeMode.dark;
    });
    await ThemeService.instance.save(_mode);
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'MarkLite',
      themeMode: _mode,
      theme: _lightTheme(),
      darkTheme: _darkTheme(),
      home: MarkdownEditorScreen(
        initialArgs: widget.initialArgs,
        isDarkMode: _isDark,
        onToggleTheme: _toggleTheme,
      ),
    );
  }

  ThemeData _lightTheme() {
    final scheme = ColorScheme.fromSeed(
      seedColor: Colors.grey,
      brightness: Brightness.light,
    );
    return ThemeData(
      colorScheme: scheme,
      useMaterial3: true,
      scaffoldBackgroundColor: scheme.surface,
      appBarTheme: AppBarTheme(
        backgroundColor: scheme.surface,
        foregroundColor: scheme.onSurface,
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: scheme.surface,
      ),
      textSelectionTheme: TextSelectionThemeData(
        cursorColor: scheme.onSurface,
        selectionColor: scheme.primary.withOpacity(0.35),
        selectionHandleColor: scheme.onSurface,
      ),
    );
  }

  ThemeData _darkTheme() {
    final scheme = ColorScheme.fromSeed(
      seedColor: Colors.grey,
      brightness: Brightness.dark,
    );
    return ThemeData(
      colorScheme: scheme,
      useMaterial3: true,
      scaffoldBackgroundColor: scheme.surface,
      appBarTheme: AppBarTheme(
        backgroundColor: scheme.surface,
        foregroundColor: scheme.onSurface,
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: scheme.surface,
      ),
      textSelectionTheme: TextSelectionThemeData(
        cursorColor: scheme.onSurface,
        selectionColor: scheme.primary.withOpacity(0.35),
        selectionHandleColor: scheme.onSurface,
      ),
    );
  }
}

/// ===== MAIN SCREEN =====
class MarkdownEditorScreen extends StatefulWidget {
  final List<String> initialArgs;
  final bool isDarkMode;
  final Future<void> Function() onToggleTheme;

  const MarkdownEditorScreen({
    super.key,
    this.initialArgs = const [],
    required this.isDarkMode,
    required this.onToggleTheme,
  });

  @override
  State<MarkdownEditorScreen> createState() => _MarkdownEditorScreenState();
}

class _MarkdownEditorScreenState extends State<MarkdownEditorScreen> with WindowListener {
  // --- Save status indicators ---
  final ValueNotifier<bool> _isSaving = ValueNotifier(false);
  final ValueNotifier<String?> _saveMessage = ValueNotifier<String?>(null);
  Timer? _saveMsgTimer;
  void _setSaveMessage(String? msg, {Duration display = const Duration(seconds: 2)}) {
    _saveMessage.value = msg;
    _saveMsgTimer?.cancel();
    if (msg != null && display.inMilliseconds > 0) {
      _saveMsgTimer = Timer(display, () => _saveMessage.value = null);
    }
  }

  final CodeLineEditingController _controller = CodeLineEditingController.fromText(
    '# Welcome to MarkLite\n\n### We love markdown!\n\nType your Markdown here...',
    const CodeLineOptions().copyWith(indentSize: 4),
  );
  String _markdownText = '# Welcome to MarkLite\n\n### We love markdown!\n\nType your Markdown here...';
  String _lastSavedContent = '# Welcome to MarkLite\n\n### We love markdown!\n\nType your Markdown here...';
  bool _isViewMode = true;
  bool _isProgrammaticQuit = false;
  late final AppLifecycleListener _lifecycle;
  final FocusNode _textFieldFocusNode = FocusNode();
  final FocusNode _keyboardFocusNode = FocusNode();
  final FocusNode _findFocusNode = FocusNode();
  final FileService _fileService = FileService();
  final DialogService _dialogService = DialogService();
  Timer? _debounceTimer;
  final ValueNotifier<CursorPosition> _cursorPosition = ValueNotifier(const CursorPosition(1, 1));
  final ValueNotifier<bool> _isInsertMode = ValueNotifier(true);
  final ValueNotifier<bool> _isCapsLockOn = ValueNotifier(false);
  final ValueNotifier<DocumentStats> _documentStats = ValueNotifier(const DocumentStats(0, 0));
  bool _isProcessingShortcut = false;
  bool _showFindPanel = false;
  final CodeScrollController _scrollController = CodeScrollController();

  // Estimated line height for smooth scrolling
  final double _estimatedLineHeight = 20.0;

  @override
  void initState() {
    super.initState();

    windowManager.addListener(this);
    windowManager.setPreventClose(true);

    _lifecycle = AppLifecycleListener(
      onExitRequested: () async {
        final ok = await _checkUnsavedChanges('quitting', proceedOnSave: false);
        return ok ? AppExitResponse.exit : AppExitResponse.cancel;
      },
    );

    windowManager.setTitle('MarkLite');

    RawKeyboard.instance.addListener(_handleKeyEvent);
    
    if (widget.initialArgs.isNotEmpty && widget.initialArgs.first.endsWith('.md')) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _fileService.loadFileFromPath(widget.initialArgs.first).then(
          (result) {
            result.fold(
              (error) => _dialogService.showError(context, error, _keyboardFocusNode),
              (data) => _updateState(data.content, data.file, newFile: false),
            );
          },
        );
      });
    }

    _updateDocumentStats();
    _controller.addListener(_onControllerChanged);

    // Request focus on init to ensure shortcuts work without clicking
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _keyboardFocusNode.requestFocus();
    });
  }

  @override
  void dispose() {
    _saveMsgTimer?.cancel();
    _lifecycle.dispose();
    _debounceTimer?.cancel();
    _controller.dispose();
    _textFieldFocusNode.dispose();
    _keyboardFocusNode.dispose();
    _findFocusNode.dispose();
    _cursorPosition.dispose();
    _isInsertMode.dispose();
    _isCapsLockOn.dispose();
    _documentStats.dispose();
    windowManager.removeListener(this);
    RawKeyboard.instance.removeListener(_handleKeyEvent);
    super.dispose();
  }

  // Ensure our keyboard focus returns after native dialogs
  @override
  void onWindowFocus() {
    _keyboardFocusNode.requestFocus();
  }

  @override
  void onWindowClose() async {
    if (_isProgrammaticQuit) {
      final ok = await _checkUnsavedChanges('quitting', proceedOnSave: false);
      if (ok) {
        await windowManager.setPreventClose(false);
        await windowManager.close();
        return;
      } else {
        _isProgrammaticQuit = false;
        return;
      }
    } else {
      final ok = await _checkUnsavedChanges('quitting', proceedOnSave: false);
      if (ok) {
        await windowManager.setPreventClose(false);
        await windowManager.close();
        return;
      } else {
        return;
      }
    }
  }

  int _positionToOffset(CodeLinePosition position) {
    int offset = 0;
    final lines = _controller.codeLines;
    for (int i = 0; i < position.index && i < lines.length; i++) {
      offset += lines[i].text.length + 1;
    }
    offset += position.offset.toInt();
    return offset;
  }

  CodeLinePosition _offsetToPosition(int charOffset) {
    final lines = _controller.codeLines;
    int currentOffset = 0;
    for (int i = 0; i < lines.length; i++) {
      final lineLength = lines[i].text.length + 1;
      if (currentOffset + lineLength > charOffset) {
        return CodeLinePosition(index: i, offset: charOffset - currentOffset);
      }
      currentOffset += lineLength;
    }
    return CodeLinePosition(index: lines.length - 1, offset: lines.last.text.length);
  }

  void _handleKeyEvent(RawKeyEvent event) {
    if (event is RawKeyDownEvent) {
      if (event.logicalKey == LogicalKeyboardKey.capsLock) {
        _isCapsLockOn.value = !_isCapsLockOn.value;
      } else if (event.logicalKey == LogicalKeyboardKey.insert) {
        _isInsertMode.value = !_isInsertMode.value;
      }
    }
  }

  void _onControllerChanged() {
    _updateCursorPosition();
    _updateDocumentStats();
    _debounceTimer?.cancel();
    _debounceTimer = Timer(const Duration(milliseconds: 300), () {
      setState(() {
        _markdownText = _controller.text;
      });
    });
  }

  void _updateCursorPosition() {
    final text = _controller.text;
    final selection = _controller.selection;
    if (text.isEmpty || selection.baseIndex < 0 || selection.baseOffset < 0) {
      _cursorPosition.value = const CursorPosition(1, 1);
      return;
    }
    final position = CodeLinePosition(index: selection.baseIndex, offset: selection.baseOffset);
    final offset = _positionToOffset(position);
    if (offset < 0 || offset > text.length) {
      _cursorPosition.value = const CursorPosition(1, 1);
      return;
    }
    final lines = text.substring(0, offset).split('\n');
    final row = lines.length;
    final column = lines.isEmpty ? 1 : lines.last.length + 1;
    _cursorPosition.value = CursorPosition(row, column);
  }

  void _updateDocumentStats() {
    final text = _controller.text;
    final charCount = text.length;
    final wordCount = text.trim().isEmpty ? 0 : text.trim().split(RegExp(r'\s+')).length;
    _documentStats.value = DocumentStats(wordCount, charCount);
  }

  void _updateState(String content, File? file, {required bool newFile}) {
    setState(() {
      _controller.text = content;
      _markdownText = content;
      _lastSavedContent = content;
      _fileService.setCurrentFile(file);
      windowManager.setTitle(file != null ? 'MarkLite - ${file.path}' : 'MarkLite');
      if (newFile) {
        _isViewMode = false;
      }
    });
    _updateCursorPosition();
    _updateDocumentStats();
  }

  void _toggleMode() {
    setState(() {
      _isViewMode = !_isViewMode;
    });
    _updateCursorPosition();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_isViewMode) {
        _keyboardFocusNode.requestFocus();
      } else {
        _textFieldFocusNode.requestFocus();
      }
    });
  }

  void _onTextFieldChanged() {
    if (_isInsertMode.value) {
      _onControllerChanged();
      return;
    }
    final selection = _controller.selection;
    final text = _controller.text;
    if (text.isEmpty || selection.baseIndex < 0 || selection.baseOffset < 0) {
      return;
    }
    final position = CodeLinePosition(index: selection.baseIndex, offset: selection.baseOffset);
    final offset = _positionToOffset(position);
    if (offset < 0 || offset >= text.length) {
      return;
    }
    _onControllerChanged();
    final newPosition = _offsetToPosition(offset);
    _controller.selection = CodeLineSelection(
      baseIndex: newPosition.index,
      baseOffset: newPosition.offset,
      extentIndex: newPosition.index,
      extentOffset: newPosition.offset,
    );
  }

  Future<bool> _checkUnsavedChanges(String action, {bool proceedOnSave = true}) async {
    if (_controller.text == _lastSavedContent) {
      return true;
    }

    final result = await _dialogService.showUnsavedChangesDialog(
      context,
      action: action,
      onSave: _saveFile,
      onSaveAs: _saveAsFile,
      updateState: _updateState,
      fileService: _fileService,
      content: _controller.text,
      focusNode: _keyboardFocusNode,
    );

    if (result == UnsavedChangesAction.save) {
      return proceedOnSave;
    }
    if (result == UnsavedChangesAction.discard) {
      return true;
    }
    return false;
  }

  void _scrollToLineIndex(int lineIndex) {
    try {
      _scrollController.verticalScroller.animateTo(
        lineIndex * _estimatedLineHeight,
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeInOut,
      );
    } catch (_) {}
  }

  void _goToLine(int lineNumber) {
    final text = _controller.text;
    final lines = text.split('\n');
    if (lineNumber < 1 || lineNumber > lines.length) {
      _dialogService.showError(context, 'Line number out of range.', _textFieldFocusNode);
      return;
    }

    int offset = 0;
    for (int i = 0; i < lineNumber - 1; i++) {
      offset += lines[i].length + 1;
    }

    final position = _offsetToPosition(offset);
    _controller.selection = CodeLineSelection(
      baseIndex: position.index,
      baseOffset: position.offset,
      extentIndex: position.index,
      extentOffset: position.offset,
    );
    _scrollToLineIndex(lineNumber - 1);
    _textFieldFocusNode.requestFocus();
    _onControllerChanged();
    _updateCursorPosition();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final toolbarBg = cs.surface;
    final toolbarFg = cs.onSurface;
    //final surfaceVariant = cs.surfaceVariant;

    return RawKeyboardListener(
      focusNode: _keyboardFocusNode,
      autofocus: true,
      onKey: (RawKeyEvent event) {
        if (event is RawKeyDownEvent) {
          // Numpad Enter -> newline in edit mode
          if (!_isViewMode && event.logicalKey == LogicalKeyboardKey.numpadEnter) {
            final sel = _controller.selection;
            final base = _positionToOffset(CodeLinePosition(index: sel.baseIndex, offset: sel.baseOffset));
            final extent = _positionToOffset(CodeLinePosition(index: sel.extentIndex, offset: sel.extentOffset));
            final startOffset = base < extent ? base : extent;
            final endOffset = base < extent ? extent : base;

            final newText = _controller.text.replaceRange(startOffset, endOffset, '\n');
            _controller.text = newText;

            final newPos = _offsetToPosition(startOffset + 1);
            _controller.selection = CodeLineSelection(
              baseIndex: newPos.index,
              baseOffset: newPos.offset,
              extentIndex: newPos.index,
              extentOffset: newPos.offset,
            );
            _onControllerChanged();
            return;
          }
          if (_isProcessingShortcut) return;
          _isProcessingShortcut = true;

          _Shortcuts.handleShortcut(
            event.logicalKey,
            HardwareKeyboard.instance.logicalKeysPressed,
            _isViewMode,
            _controller,
            _newFile,
            _openFile,
            _saveFile,
            _saveAsFile,
            _quitApp,
            _showAboutDialog,
            _showFindDialog,
            _showGoToLineDialog,
            () {}, // findNext placeholder
            () {}, // findPrevious placeholder
            context,
            _keyboardFocusNode,
          );

          Future.delayed(const Duration(milliseconds: 200), () {
            _isProcessingShortcut = false;
            FocusManager.instance.primaryFocus?.unfocus();
            if (_isViewMode) {
              _keyboardFocusNode.requestFocus();
            } else if (_showFindPanel) {
              FocusManager.instance.primaryFocus?.requestFocus();
            } else {
              _textFieldFocusNode.requestFocus();
            }
          });
        }
      },
      child: Scaffold(
        body: Column(
          children: [
            Container(
              color: toolbarBg,
              padding: const EdgeInsets.symmetric(horizontal: 8.0, vertical: 4.0),
              child: ToolbarWidget(
                isViewMode: _isViewMode,
                hasSelection: !_isViewMode && !_controller.selection.isCollapsed,
                onNew: _newFile,
                onOpen: _openFile,
                onSave: _saveFile,
                onSaveAs: _saveAsFile,
                onQuit: _quitApp,
                onCut: () {
                  _controller.cut();
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    _textFieldFocusNode.requestFocus();
                  });
                },
                onCopy: () {
                  _controller.copy();
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    _textFieldFocusNode.requestFocus();
                  });
                },
                onPaste: () {
                  _controller.paste();
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    _textFieldFocusNode.requestFocus();
                  });
                },
                onFind: _showFindDialog,
                onGoToLine: _showGoToLineDialog,
                onAbout: _showAboutDialog,
                onToggleMode: _toggleMode,
                editorFocusNode: _textFieldFocusNode,
                // NEW: theme toggle props
                isDarkMode: widget.isDarkMode,
                onToggleTheme: widget.onToggleTheme,
                foregroundColor: toolbarFg,
              ),
            ),
            Expanded(
              child: _isViewMode ? _buildPreview() : _buildEditor(),
            ),
            if (!_isViewMode && _showFindPanel)
              CodeFindPanelView(
                controller: _controller,
                findController: CodeFindController(_controller),
                readOnly: false,
                onClose: () {
                  setState(() => _showFindPanel = false);
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    _textFieldFocusNode.requestFocus();
                  });
                },
                findFocusNode: _findFocusNode,
                replaceFocusNode: FocusNode(),
                editorFocusNode: _textFieldFocusNode,
                scrollController: _scrollController,
              ),
            if (!_isViewMode)
              Row(
                children: [
                  Expanded(
                    child: StatusBarWidget(
                      cursorPosition: _cursorPosition,
                      isInsertMode: _isInsertMode,
                      isCapsLockOn: _isCapsLockOn,
                      documentStats: _documentStats,
                    ),
                  ),
                  ValueListenableBuilder<bool>(
                    valueListenable: _isSaving,
                    builder: (context, saving, _) {
                      return ValueListenableBuilder<String?>(
                        valueListenable: _saveMessage,
                        builder: (context, msg, __) {
                          if (saving) {
                            return Row(
                              children: [
                                const SizedBox(width: 12),
                                const SizedBox(width: 12, height: 12, child: CircularProgressIndicator(strokeWidth: 2)),
                                const SizedBox(width: 6),
                                Text('Saving...', style: TextStyle(fontSize: 12, color: toolbarFg)),
                              ],
                            );
                          }
                          if (msg != null) {
                            return Row(
                              children: [
                                const SizedBox(width: 12),
                                Text(msg, style: TextStyle(fontSize: 12, color: toolbarFg)),
                              ],
                            );
                          }
                          return const SizedBox.shrink();
                        },
                      );
                    },
                  ),
                ],
              ),
          ],
        ),
      ),
    );
  }

  /// Editor
  Widget _buildEditor() {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final textColor = cs.onSurface;
    final cursorColor = cs.onSurface;
    final selColor = cs.primary.withOpacity(0.35);
    final borderColor = cs.outline;

    final isDark = theme.brightness == Brightness.dark;

    return Padding(
      padding: const EdgeInsets.all(8.0),
      child: Container(
        padding: const EdgeInsets.all(8.0),
        decoration: BoxDecoration(
          border: Border.all(color: borderColor),
          borderRadius: BorderRadius.circular(4.0),
        ),
        child: CodeEditor(
          focusNode: _textFieldFocusNode,
          controller: _controller,
          scrollController: _scrollController,
          style: CodeEditorStyle(
            fontSize: 16,
            textColor: textColor,
            cursorColor: cursorColor,
            selectionColor: selColor,
            codeTheme: CodeHighlightTheme(
              languages: {'markdown': CodeHighlightThemeMode(mode: langMarkdown)},
              theme: isDark ? atomOneDarkTheme : atomOneLightTheme,
            ),
          ),
          indicatorBuilder: (context, editingController, chunkController, notifier) {
            return Row(
              children: [
                DefaultCodeLineNumber(controller: editingController, notifier: notifier),
                DefaultCodeChunkIndicator(width: 20, controller: chunkController, notifier: notifier),
              ],
            );
          },
          wordWrap: false,
          onChanged: (_) {
            _onTextFieldChanged();
          },
        ),
      ),
    );
  }

  /// Preview
  Widget _buildPreview() {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final codeBg = cs.surfaceVariant;

    return Padding(
      padding: const EdgeInsets.all(8.0),
      child: Markdown(
        data: _markdownText,
        padding: const EdgeInsets.all(8.0),
        styleSheet: MarkdownStyleSheet(
          p: const TextStyle(fontSize: 16),
          h1: const TextStyle(fontSize: 32, fontWeight: FontWeight.bold),
          h2: const TextStyle(fontSize: 24, fontWeight: FontWeight.bold),
          h3: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
          code: TextStyle(fontFamily: 'monospace', backgroundColor: codeBg),
          blockquoteDecoration: BoxDecoration(
            color: cs.surfaceVariant.withOpacity(0.6),
            borderRadius: BorderRadius.circular(4),
          ),
        ),
      ),
    );
  }

  void _newFile() async {
    if (await _checkUnsavedChanges('creating a new file')) {
      _dialogService.showConfirmation(
        context,
        title: 'New File',
        message: 'This will clear the current Markdown content. Proceed?',
        onConfirm: () {
          _updateState('', null, newFile: true);
          Navigator.of(context).pop();
          WidgetsBinding.instance.addPostFrameCallback((_) {
            _textFieldFocusNode.requestFocus();
          });
        },
        focusNode: _keyboardFocusNode,
      );
    }
  }

  void _openFile() async {
    if (await _checkUnsavedChanges('opening a file')) {
      _fileService.openFile().then(
        (result) {
          result.fold(
            (error) => _dialogService.showError(context, error, _keyboardFocusNode),
            (data) {
              if (data.file != null) {
                _updateState(data.content, data.file, newFile: false);
              }
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (_isViewMode) {
                  _keyboardFocusNode.requestFocus();
                } else {
                  _textFieldFocusNode.requestFocus();
                }
              });
            },
          );
        },
      );
    }
  }

  void _saveFile() {
    _isSaving.value = true;
    _setSaveMessage('Saving...');
    _fileService.saveFile(_controller.text).then(
      (result) {
        result.fold(
          (error) {
            _isSaving.value = false;
            _setSaveMessage('Save failed');
            _dialogService.showError(context, error, _keyboardFocusNode);
          },
          (file) {
            if (file != null) {
              _updateState(_controller.text, file, newFile: false);
              _isSaving.value = false;
              _setSaveMessage('Saved');
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (_isViewMode) {
                  _keyboardFocusNode.requestFocus();
                } else {
                  _textFieldFocusNode.requestFocus();
                }
              });
            } else {
              _isSaving.value = false;
              _saveAsFile();
            }
          },
        );
      },
    );
  }

  void _saveAsFile() {
    _isSaving.value = true;
    _setSaveMessage('Saving...');
    _fileService.saveAsFile(_controller.text).then(
      (result) {
        result.fold(
          (error) {
            _isSaving.value = false;
            _setSaveMessage('Save failed');
            _dialogService.showError(context, error, _keyboardFocusNode);
          },
          (file) {
            if (file != null) {
              _updateState(_controller.text, file, newFile: false);
              _isSaving.value = false;
              _setSaveMessage('Saved');
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (_isViewMode) {
                  _keyboardFocusNode.requestFocus();
                } else {
                  _textFieldFocusNode.requestFocus();
                }
              });
            } else {
              _isSaving.value = false;
              _setSaveMessage(null);
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (_isViewMode) {
                  _keyboardFocusNode.requestFocus();
                } else {
                  _textFieldFocusNode.requestFocus();
                }
              });
            }
          },
        );
      },
    );
  }

  void _quitApp() async {
    _isProgrammaticQuit = true;
    await windowManager.close();
  }

  void _showAboutDialog() {
    _dialogService.showAbout(context, _keyboardFocusNode);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_isViewMode) {
        _keyboardFocusNode.requestFocus();
      } else {
        _textFieldFocusNode.requestFocus();
      }
    });
  }

  void _showFindDialog() {
    if (!_isViewMode) {
      setState(() {
        _showFindPanel = true;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _findFocusNode.requestFocus();
      });
    }
  }

  void _showGoToLineDialog() {
    if (!_isViewMode) {
      _dialogService.showGoToLineDialog(context, _goToLine, _textFieldFocusNode);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _textFieldFocusNode.requestFocus();
      });
    }
  }
}

/// Data class to hold cursor position.
class CursorPosition {
  final int row;
  final int column;
  const CursorPosition(this.row, this.column);
}

/// Data class to hold document stats.
class DocumentStats {
  final int wordCount;
  final int charCount;
  const DocumentStats(this.wordCount, this.charCount);
}

/// Status bar
class StatusBarWidget extends StatelessWidget {
  final ValueNotifier<CursorPosition> cursorPosition;
  final ValueNotifier<bool> isInsertMode;
  final ValueNotifier<bool> isCapsLockOn;
  final ValueNotifier<DocumentStats> documentStats;
  const StatusBarWidget({
    super.key,
    required this.cursorPosition,
    required this.isInsertMode,
    required this.isCapsLockOn,
    required this.documentStats,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      height: 24,
      color: cs.surface,
      padding: const EdgeInsets.symmetric(horizontal: 8.0),
      child: Row(
        children: [
          ValueListenableBuilder<bool>(
            valueListenable: isInsertMode,
            builder: (context, insertMode, child) {
              return Text('INS: ${insertMode ? 'On' : 'Off'}',
                  style: TextStyle(fontSize: 12, color: cs.onSurface));
            },
          ),
          const SizedBox(width: 16),
          ValueListenableBuilder<bool>(
            valueListenable: isCapsLockOn,
            builder: (context, capsLockOn, child) {
              return Text('CAP: ${capsLockOn ? 'On' : 'Off'}',
                  style: TextStyle(fontSize: 12, color: cs.onSurface));
            },
          ),
          const SizedBox(width: 16),
          ValueListenableBuilder<DocumentStats>(
            valueListenable: documentStats,
            builder: (context, stats, child) {
              return Text(
                'Words: ${stats.wordCount}, Chars: ${stats.charCount}',
                style: TextStyle(fontSize: 12, color: cs.onSurface),
              );
            },
          ),
          const Spacer(),
          ValueListenableBuilder<CursorPosition>(
            valueListenable: cursorPosition,
            builder: (context, position, child) {
              return Text('Line: ${position.row}, Col: ${position.column}',
                  style: TextStyle(fontSize: 12, color: cs.onSurface));
            },
          ),
        ],
      ),
    );
  }
}

/// Toolbar with actions + THEME TOGGLE
class ToolbarWidget extends StatelessWidget {
  final bool isViewMode;
  final bool hasSelection;
  final VoidCallback onNew;
  final VoidCallback onOpen;
  final VoidCallback onSave;
  final VoidCallback onSaveAs;
  final VoidCallback onQuit;
  final VoidCallback onCut;
  final VoidCallback onCopy;
  final VoidCallback onPaste;
  final VoidCallback onFind;
  final VoidCallback onGoToLine;
  final VoidCallback onAbout;
  final VoidCallback onToggleMode;
  final FocusNode editorFocusNode;

  // NEW for theme
  final bool isDarkMode;
  final VoidCallback onToggleTheme;
  final Color foregroundColor;

  const ToolbarWidget({
    super.key,
    required this.isViewMode,
    required this.hasSelection,
    required this.onNew,
    required this.onOpen,
    required this.onSave,
    required this.onSaveAs,
    required this.onQuit,
    required this.onCut,
    required this.onCopy,
    required this.onPaste,
    required this.onFind,
    required this.onGoToLine,
    required this.onAbout,
    required this.onToggleMode,
    required this.editorFocusNode,
    // NEW
    required this.isDarkMode,
    required this.onToggleTheme,
    required this.foregroundColor,
  });

  @override
  Widget build(BuildContext context) {
    final iconColor = foregroundColor;
    final textColor = foregroundColor;
    final borderColor = foregroundColor;

    return Row(
      mainAxisAlignment: MainAxisAlignment.start,
      children: [
        IconButton(
          icon: const Icon(Icons.add),
          color: iconColor,
          tooltip: 'New (Ctrl+N)',
          onPressed: onNew,
        ),
        IconButton(
          icon: const Icon(Icons.folder_open),
          color: iconColor,
          tooltip: 'Open (Ctrl+O)',
          onPressed: onOpen,
        ),
        IconButton(
          icon: const Icon(Icons.save),
          color: iconColor,
          tooltip: 'Save (Ctrl+S)',
          onPressed: onSave,
        ),
        IconButton(
          icon: const Icon(Icons.save_as),
          color: iconColor,
          tooltip: 'Save As (Ctrl+Shift+S)',
          onPressed: onSaveAs,
        ),
        IconButton(
          icon: const Icon(Icons.exit_to_app),
          color: iconColor,
          tooltip: 'Quit (Ctrl+Q)',
          onPressed: onQuit,
        ),
        const SizedBox(width: 8.0),
        IconButton(
          icon: const Icon(Icons.content_cut),
          color: iconColor,
          tooltip: 'Cut (Ctrl+X)',
          onPressed: isViewMode ? null : (hasSelection ? onCut : null),
        ),
        IconButton(
          icon: const Icon(Icons.content_copy),
          color: iconColor,
          tooltip: 'Copy (Ctrl+C)',
          onPressed: isViewMode ? null : (hasSelection ? onCopy : null),
        ),
        IconButton(
          icon: const Icon(Icons.content_paste),
          color: iconColor,
          tooltip: 'Paste (Ctrl+V)',
          onPressed: isViewMode ? null : onPaste,
        ),
        IconButton(
          icon: const Icon(Icons.search),
          color: iconColor,
          tooltip: 'Find/Replace (Ctrl+F)',
          onPressed: isViewMode ? null : onFind,
        ),
        IconButton(
          icon: const Icon(Icons.format_line_spacing),
          color: iconColor,
          tooltip: 'Go to Line (Ctrl+G)',
          onPressed: isViewMode ? null : onGoToLine,
        ),
        const SizedBox(width: 8.0),
        IconButton(
          tooltip: isDarkMode ? 'Switch to Light' : 'Switch to Dark',
          color: iconColor,
          icon: Icon(isDarkMode ? Icons.light_mode : Icons.dark_mode),
          onPressed: () => onToggleTheme(),
        ),
        IconButton(
          icon: const Icon(Icons.help),
          color: iconColor,
          tooltip: 'About (F1)',
          onPressed: onAbout,
        ),
        const Spacer(),
        // THEME TOGGLE BUTTON

        const SizedBox(width: 8),
        TextButton.icon(
          icon: Icon(
            isViewMode ? Icons.edit : Icons.visibility,
            size: 24,
            color: iconColor,
          ),
          label: Text(
            isViewMode ? 'Edit' : 'View',
            style: TextStyle(fontSize: 14, color: textColor),
          ),
          style: TextButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 12.0, vertical: 8.0),
            side: BorderSide(color: borderColor),
            iconColor: iconColor,
            foregroundColor: textColor,
          ),
          onPressed: onToggleMode,
        ),
      ],
    );
  }
}

/// Find/Replace panel (unchanged behavior; colors adapt via theme)
class CodeFindPanelView extends StatefulWidget {
  final CodeLineEditingController controller;
  final CodeFindController findController;
  final bool readOnly;
  final VoidCallback onClose;
  final FocusNode findFocusNode;
  final FocusNode replaceFocusNode;
  final FocusNode editorFocusNode;
  final CodeScrollController scrollController;

  const CodeFindPanelView({
    super.key,
    required this.controller,
    required this.findController,
    required this.readOnly,
    required this.onClose,
    required this.findFocusNode,
    required this.replaceFocusNode,
    required this.editorFocusNode,
    required this.scrollController,
  });

  @override
  State<CodeFindPanelView> createState() => _CodeFindPanelViewState();
}

class _CodeFindPanelViewState extends State<CodeFindPanelView> {
  final TextEditingController _findController = TextEditingController();
  final TextEditingController _replaceController = TextEditingController();
  int _currentMatchIndex = -1;
  List<CodeLineSelection> _matches = [];
  final double _lineHeight = 20.0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      widget.findFocusNode.requestFocus();
    });
  }

  @override
  void dispose() {
    _findController.dispose();
    _replaceController.dispose();
    widget.replaceFocusNode.dispose();
    super.dispose();
  }

  void _search() {
    final query = _findController.text.toLowerCase();
    if (query.isEmpty) {
      setState(() {
        _matches = [];
        _currentMatchIndex = -1;
        widget.controller.selection = widget.controller.selection.copyWith(
          baseIndex: widget.controller.selection.baseIndex,
          baseOffset: widget.controller.selection.baseOffset,
          extentIndex: widget.controller.selection.baseIndex,
          extentOffset: widget.controller.selection.baseOffset,
        );
      });
      return;
    }

    final text = widget.controller.text.toLowerCase();
    _matches = [];
    int offset = 0;
    while (offset < text.length) {
      final index = text.indexOf(query, offset);
      if (index == -1) break;
      int lineIndex = 0;
      int charOffset = 0;
      for (int i = 0; i < widget.controller.codeLines.length; i++) {
        final lineLength = widget.controller.codeLines[i].text.length + 1;
        if (charOffset + lineLength > index) {
          lineIndex = i;
          break;
        }
        charOffset += lineLength;
      }
      final startOffsetInLine = index - charOffset;
      final endOffsetInLine = startOffsetInLine + query.length;
      _matches.add(CodeLineSelection(
        baseIndex: lineIndex,
        baseOffset: startOffsetInLine,
        extentIndex: lineIndex,
        extentOffset: endOffsetInLine,
      ));
      offset = index + query.length;
    }

    setState(() {
      _currentMatchIndex = _matches.isNotEmpty ? 0 : -1;
      if (_currentMatchIndex >= 0) {
        widget.controller.selection = _matches[_currentMatchIndex];
        _scrollToSelection();
      }
    });
    FocusManager.instance.primaryFocus?.requestFocus();
  }

  void _nextMatch() {
    if (_matches.isEmpty) return;
    setState(() {
      _currentMatchIndex = (_currentMatchIndex + 1) % _matches.length;
      widget.controller.selection = _matches[_currentMatchIndex];
      _scrollToSelection();
    });
    FocusManager.instance.primaryFocus?.requestFocus();
  }

  void _previousMatch() {
    if (_matches.isEmpty) return;
    setState(() {
      _currentMatchIndex = (_currentMatchIndex - 1) < 0 ? _matches.length - 1 : _currentMatchIndex - 1;
      widget.controller.selection = _matches[_currentMatchIndex];
      _scrollToSelection();
    });
    FocusManager.instance.primaryFocus?.requestFocus();
  }

  void _replace() {
    if (_currentMatchIndex < 0) return;
    final match = _matches[_currentMatchIndex];
    final startOffset = _positionToOffset(match.base);
    final endOffset = _positionToOffset(match.extent);
    final newText = widget.controller.text.replaceRange(startOffset, endOffset, _replaceController.text);
    widget.controller.text = newText;
    _search();
    FocusManager.instance.primaryFocus?.requestFocus();
  }

  void _replaceAll() {
    if (_matches.isEmpty) return;
    String newText = widget.controller.text;
    for (var match in List.from(_matches).reversed) {
      final startOffset = _positionToOffset(match.base);
      final endOffset = _positionToOffset(match.extent);
      newText = newText.replaceRange(startOffset, endOffset, _replaceController.text);
    }
    widget.controller.text = newText;
    _search();
    FocusManager.instance.primaryFocus?.requestFocus();
  }

  void _scrollToSelection() {
    if (_currentMatchIndex >= 0 && _currentMatchIndex < _matches.length) {
      final lineIndex = _matches[_currentMatchIndex].baseIndex;
      widget.scrollController.verticalScroller.animateTo(
        lineIndex * _lineHeight,
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeInOut,
      );
    }
  }

  int _positionToOffset(CodeLinePosition position) {
    int offset = 0;
    final lines = widget.controller.codeLines;
    for (int i = 0; i < position.index && i < lines.length; i++) {
      offset += lines[i].text.length + 1;
    }
    offset += position.offset.toInt();
    return offset;
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(8.0),
      color: cs.surface,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _findController,
                  focusNode: widget.findFocusNode,
                  decoration: const InputDecoration(labelText: 'Find'),
                  onSubmitted: (value) => _search(),
                ),
              ),
              const SizedBox(width: 8.0),
              Expanded(
                child: TextField(
                  controller: _replaceController,
                  focusNode: widget.replaceFocusNode,
                  decoration: const InputDecoration(labelText: 'Replace'),
                  enabled: !widget.readOnly,
                  onSubmitted: (value) => _replace(),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8.0),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              Text(
                _matches.isEmpty ? 'No matches found' : 'Match ${_currentMatchIndex + 1} of ${_matches.length}',
                style: const TextStyle(fontSize: 12),
              ),
              const SizedBox(width: 8.0),
              ElevatedButton(onPressed: _search, child: const Text('Find')),
              const SizedBox(width: 8.0),
              ElevatedButton(onPressed: _matches.isNotEmpty ? _nextMatch : null, child: const Text('Next')),
              const SizedBox(width: 8.0),
              ElevatedButton(onPressed: _matches.isNotEmpty ? _previousMatch : null, child: const Text('Previous')),
              const SizedBox(width: 8.0),
              if (!widget.readOnly) ElevatedButton(onPressed: _currentMatchIndex >= 0 ? _replace : null, child: const Text('Replace')),
              if (!widget.readOnly) const SizedBox(width: 8.0),
              if (!widget.readOnly) ElevatedButton(onPressed: _matches.isNotEmpty ? _replaceAll : null, child: const Text('Replace All')),
              const SizedBox(width: 8.0),
              ElevatedButton(onPressed: widget.onClose, child: const Text('Close')),
            ],
          ),
        ],
      ),
    );
  }
}

/// ===== FILE SERVICE =====
class FileService {
  File? _currentFile;

  File? get currentFile => _currentFile;
  void setCurrentFile(File? file) => _currentFile = file;

  Future<Either<String, FileData>> openFile() async {
    try {
      const md = fs.XTypeGroup(label: 'Markdown', extensions: <String>['md']);
      final fs.XFile? picked = await fs.openFile(
        acceptedTypeGroups: <fs.XTypeGroup>[md],
      );
      if (picked == null) {
        return const Right(FileData('', null)); // canceled
      }
      final file = File(picked.path);
      final content = await file.readAsString();
      _currentFile = file;
      return Right(FileData(content, file));
    } catch (e) {
      return Left('Failed to open file: $e');
    }
  }

  Future<Either<String, File?>> saveFile(String content) async {
    if (_currentFile == null) return const Right(null);
    try {
      await _currentFile!.writeAsString(content);
      return Right(_currentFile);
    } catch (e) {
      return Left('Failed to save file: $e');
    }
  }

  Future<Either<String, File?>> saveAsFile(String content) async {
    try {
      final fs.FileSaveLocation? loc = await fs.getSaveLocation(
        suggestedName: (_currentFile?.uri.pathSegments.isNotEmpty ?? false)
            ? _currentFile!.uri.pathSegments.last
            : 'document.md',
      );
      if (loc == null) return const Right(null); // canceled
      final file = File(loc.path);
      await file.writeAsString(content);
      _currentFile = file;
      return Right(file);
    } catch (e) {
      return Left('Failed to save file: $e');
    }
  }

  Future<Either<String, FileData>> loadFileFromPath(String path) async {
    try {
      final file = File(path);
      if (await file.exists()) {
        final content = await file.readAsString();
        _currentFile = file;
        return Right(FileData(content, file));
      }
      return Left('File not found: $path');
    } catch (e) {
      return Left('Failed to open file: $e');
    }
  }
}

/// File content + file
class FileData {
  final String content;
  final File? file;
  const FileData(this.content, this.file);
}

/// Unsaved changes choices
enum UnsavedChangesAction { save, discard, cancel }

/// ===== DIALOGS =====
class DialogService {
  ButtonStyle _buttonStyle(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ButtonStyle(
      foregroundColor: WidgetStateProperty.all(cs.onSurface),
      side: WidgetStateProperty.all(BorderSide(color: cs.onSurface)),
    );
  }

  void showError(BuildContext context, String message, FocusNode focusNode) {
    showDialog(
      context: context,
      builder: (context) {
        final style = _buttonStyle(context);
        return AlertDialog(
          title: const Text('Error'),
          content: Text(message),
          actions: [
            TextButton(
              style: style,
              onPressed: () {
                Navigator.of(context).pop();
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  focusNode.requestFocus();
                });
              },
              child: const Text('OK'),
            ),
          ],
        );
      },
    );
  }

  void showConfirmation(
    BuildContext context, {
    required String title,
    required String message,
    required VoidCallback onConfirm,
    required FocusNode focusNode,
  }) {
    showDialog(
      context: context,
      builder: (context) {
        final style = _buttonStyle(context);
        return AlertDialog(
          title: Text(title),
          content: Text(message),
          actions: [
            TextButton(
              style: style,
              onPressed: () {
                onConfirm();
              },
              child: const Text('OK'),
            ),
            TextButton(
              style: style,
              onPressed: () {
                Navigator.of(context).pop();
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  focusNode.requestFocus();
                });
              },
              child: const Text('Cancel'),
            ),
          ],
        );
      },
    );
  }

  void showAbout(BuildContext context, FocusNode focusNode) {
    showDialog(
      context: context,
      builder: (context) {
        final style = _buttonStyle(context);
        return AlertDialog(
          title: const Text('About MarkLite'),
          content: SizedBox(
            width: 300,
            height: 140,
            child: Markdown(
              data: '''
**MarkLite**  
Lightweight Markdown Viewer/Editor  
Version: 0.2.0  
Author: Mike Chilson  
Email: [marklite.viewer@gmail.com](mailto:marklite.viewer@gmail.com?subject=MarkLite%20Support)  
Web: [https://marklite.app](https://marklite.app)  
Copyright ${DateTime.now().year}, Mike Chilson
              ''',
              padding: EdgeInsets.zero,
              onTapLink: (text, href, title) async {
                if (href == null) return;
                final uri = Uri.parse(href);
                await launchUrl(uri, mode: LaunchMode.externalApplication);
              },
            ),
          ),
          actions: [
            TextButton(
              style: style,
              onPressed: () {
                Navigator.of(context).pop();
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  focusNode.requestFocus();
                });
              },
              child: const Text('OK'),
            ),
          ],
        );
      },
    );
  }

  Future<UnsavedChangesAction> showUnsavedChangesDialog(
    BuildContext context, {
    required String action,
    required VoidCallback onSave,
    required VoidCallback onSaveAs,
    required void Function(String, File?, {required bool newFile}) updateState,
    required FileService fileService,
    required String content,
    required FocusNode focusNode,
  }) async {
    final result = await showDialog<UnsavedChangesAction>(
      context: context,
      builder: (context) {
        final style = _buttonStyle(context);
        return AlertDialog(
          title: const Text('Unsaved Changes'),
          content: Text('You have unsaved changes. Save before $action?'),
          actions: [
            TextButton(
              style: style,
              onPressed: () {
                Navigator.of(context).pop(UnsavedChangesAction.save);
              },
              child: const Text('Save'),
            ),
            TextButton(
              style: style,
              onPressed: () {
                Navigator.of(context).pop(UnsavedChangesAction.discard);
              },
              child: const Text('Discard'),
            ),
            TextButton(
              style: style,
              onPressed: () {
                Navigator.of(context).pop(UnsavedChangesAction.cancel);
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  focusNode.requestFocus();
                });
              },
              child: const Text('Cancel'),
            ),
          ],
        );
      },
    );

    if (result == UnsavedChangesAction.save) {
      await fileService.saveFile(content).then(
        (result) {
          result.fold(
            (error) => showError(context, error, focusNode),
            (file) {
              if (file != null) {
                updateState(content, file, newFile: false);
              } else {
                onSaveAs();
              }
            },
          );
        },
      );
    }

    return result ?? UnsavedChangesAction.cancel;
  }

  void showGoToLineDialog(
    BuildContext context,
    void Function(int) onGoToLine,
    FocusNode focusNode,
  ) {
    showDialog(
      context: context,
      builder: (context) => _GoToLineDialog(
        onGoToLine: onGoToLine,
        blackButtonStyle: _buttonStyle(context),
        focusNode: focusNode,
      ),
    );
  }
}

/// Go To Line dialog
class _GoToLineDialog extends StatefulWidget {
  final void Function(int) onGoToLine;
  final ButtonStyle blackButtonStyle;
  final FocusNode focusNode;

  const _GoToLineDialog({
    required this.onGoToLine,
    required this.blackButtonStyle,
    required this.focusNode,
  });

  @override
  State<_GoToLineDialog> createState() => _GoToLineDialogState();
}

class _GoToLineDialogState extends State<_GoToLineDialog> {
  final TextEditingController _lineController = TextEditingController();

  @override
  void dispose() {
    _lineController.dispose();
    super.dispose();
  }

  void _performGoToLine() {
    final lineNumber = int.tryParse(_lineController.text);
    if (lineNumber != null) {
      widget.onGoToLine(lineNumber);
      Navigator.of(context).pop();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        widget.focusNode.requestFocus();
      });
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Please enter a valid line number.')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return AlertDialog(
      title: const Text('Go to Line'),
      content: SizedBox(
        width: 300,
        child: Theme(
          data: Theme.of(context).copyWith(
            textSelectionTheme: TextSelectionThemeData(
              cursorColor: cs.onSurface,
              selectionColor: cs.primary.withOpacity(0.35),
              selectionHandleColor: cs.onSurface,
            ),
          ),
          child: TextField(
            controller: _lineController,
            keyboardType: TextInputType.number,
            style: TextStyle(color: cs.onSurface),
            cursorColor: cs.onSurface,
            decoration: InputDecoration(
              hintText: 'Enter line number',
              border: OutlineInputBorder(borderSide: BorderSide(color: cs.onSurface)),
              focusedBorder: OutlineInputBorder(borderSide: BorderSide(color: cs.onSurface)),
              enabledBorder: OutlineInputBorder(borderSide: BorderSide(color: cs.onSurface)),
            ),
            onSubmitted: (_) => _performGoToLine(),
          ),
        ),
      ),
      actions: [
        TextButton(
          style: widget.blackButtonStyle,
          onPressed: _performGoToLine,
          child: const Text('Go'),
        ),
        TextButton(
          style: widget.blackButtonStyle,
          onPressed: () {
            Navigator.of(context).pop();
            WidgetsBinding.instance.addPostFrameCallback((_) {
              widget.focusNode.requestFocus();
            });
          },
          child: const Text('Cancel'),
        ),
      ],
    );
  }
}

/// ===== SHORTCUTS (unchanged logic, styling preserved) =====
class _Shortcuts {
  static final Map<SingleActivator, VoidCallback> _shortcutActions = {
    SingleActivator(LogicalKeyboardKey.keyN, control: true): () {},
    SingleActivator(LogicalKeyboardKey.keyO, control: true): () {},
    SingleActivator(LogicalKeyboardKey.keyS, control: true): () {},
    SingleActivator(LogicalKeyboardKey.keyS, control: true, shift: true): () {},
    SingleActivator(LogicalKeyboardKey.keyQ, control: true): () {},
    SingleActivator(LogicalKeyboardKey.keyF, control: true): () {},
    SingleActivator(LogicalKeyboardKey.f1): () {},
    SingleActivator(LogicalKeyboardKey.keyG, control: true): () {},
    SingleActivator(LogicalKeyboardKey.f3): () {},
    SingleActivator(LogicalKeyboardKey.f3, shift: true): () {},
  };

  static void handleShortcut(
    LogicalKeyboardKey eventKey,
    Set<LogicalKeyboardKey> keys,
    bool isViewMode,
    CodeLineEditingController controller,
    VoidCallback newFile,
    VoidCallback openFile,
    VoidCallback saveFile,
    VoidCallback saveAsFile,
    VoidCallback quit,
    VoidCallback showAbout,
    VoidCallback showFind,
    VoidCallback showGoToLine,
    VoidCallback findNext,
    VoidCallback findPrevious,
    BuildContext context,
    FocusNode focusNode,
  ) {
    // Ignore pure modifier presses
    if (eventKey == LogicalKeyboardKey.controlLeft ||
        eventKey == LogicalKeyboardKey.controlRight ||
        eventKey == LogicalKeyboardKey.shiftLeft ||
        eventKey == LogicalKeyboardKey.shiftRight ||
        eventKey == LogicalKeyboardKey.altLeft ||
        eventKey == LogicalKeyboardKey.altRight ||
        eventKey == LogicalKeyboardKey.metaLeft ||
        eventKey == LogicalKeyboardKey.metaRight) {
      return;
    }

    final allKeys = {...keys, eventKey};
    final isShiftPressed =
        allKeys.contains(LogicalKeyboardKey.shiftLeft) || allKeys.contains(LogicalKeyboardKey.shiftRight);

    for (var entry in _shortcutActions.entries) {
      final shortcut = entry.key;

      VoidCallback? action;
      if (shortcut.trigger == LogicalKeyboardKey.keyN && shortcut.control && !shortcut.shift) {
        action = newFile;
      } else if (shortcut.trigger == LogicalKeyboardKey.keyO && shortcut.control && !shortcut.shift) {
        action = openFile;
      } else if (shortcut.trigger == LogicalKeyboardKey.keyS && shortcut.control && !shortcut.shift) {
        action = saveFile;
      } else if (shortcut.trigger == LogicalKeyboardKey.keyS && shortcut.control && shortcut.shift) {
        action = saveAsFile;
      } else if (shortcut.trigger == LogicalKeyboardKey.keyQ && shortcut.control && !shortcut.shift) {
        action = quit;
      } else if (shortcut.trigger == LogicalKeyboardKey.keyF && shortcut.control && !shortcut.shift) {
        action = showFind;
      } else if (shortcut.trigger == LogicalKeyboardKey.f1 && !shortcut.control && !shortcut.shift) {
        action = showAbout;
      } else if (shortcut.trigger == LogicalKeyboardKey.keyG && shortcut.control && !shortcut.shift) {
        action = showGoToLine;
      } else if (shortcut.trigger == LogicalKeyboardKey.f3 && !shortcut.shift) {
        action = findNext;
      } else if (shortcut.trigger == LogicalKeyboardKey.f3 && shortcut.shift) {
        action = findPrevious;
      } else {
        continue;
      }

      final hasTrigger = eventKey == shortcut.trigger;
      final hasControl = !shortcut.control ||
          allKeys.contains(LogicalKeyboardKey.controlLeft) ||
          allKeys.contains(LogicalKeyboardKey.controlRight);
      final hasShift = shortcut.shift == isShiftPressed;

      if (hasTrigger && hasControl && hasShift) {
        if (shortcut.trigger == LogicalKeyboardKey.keyF ||
            shortcut.trigger == LogicalKeyboardKey.keyG ||
            shortcut.trigger == LogicalKeyboardKey.f3) {
          if (!isViewMode) {
            action();
          }
        } else {
          action();
        }
        FocusManager.instance.primaryFocus?.unfocus();
        focusNode.requestFocus();
        break;
      }
    }
  }
}

/// Either<L, R>
typedef Either<L, R> = Object;
class Left<L, R> {
  final L value;
  const Left(this.value);
}
class Right<L, R> {
  final R value;
  const Right(this.value);
}
extension EitherExtension<L, R> on Either<L, R> {
  void fold(void Function(L) onLeft, void Function(R) onRight) {
    if (this is Left<L, R>) {
      onLeft((this as Left<L, R>).value);
    } else if (this is Right<L, R>) {
      onRight((this as Right<L, R>).value);
    }
  }
}
