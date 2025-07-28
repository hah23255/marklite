import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:file_picker/file_picker.dart';
import 'package:window_manager/window_manager.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:re_editor/re_editor.dart';
import 'package:re_highlight/languages/markdown.dart';
import 'package:re_highlight/styles/atom-one-light.dart';

void
main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await windowManager.ensureInitialized();
  runApp(
    const MarkdownEditorApp(),
  );
}

/// The main application widget for MarkLite.
class MarkdownEditorApp
    extends
        StatelessWidget {
  const MarkdownEditorApp({
    super.key,
  });

  @override
  Widget build(
    BuildContext context,
  ) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'MarkLite',
      theme: ThemeData(
        primarySwatch: Colors.grey,
        primaryColor: Colors.black,
        useMaterial3: true,
      ),
      home: const MarkdownEditorScreen(),
    );
  }
}

/// The main screen for editing and viewing Markdown files.
class MarkdownEditorScreen
    extends
        StatefulWidget {
  const MarkdownEditorScreen({
    super.key,
  });

  @override
  State<
    MarkdownEditorScreen
  >
  createState() => _MarkdownEditorScreenState();
}

class _MarkdownEditorScreenState
    extends
        State<
          MarkdownEditorScreen
        > {
  final CodeLineEditingController _controller = CodeLineEditingController.fromText(
    '# Welcome to MarkLite\n\n### We love markdown!\n\nType your Markdown here...',
  );
  String _markdownText = '# Welcome to MarkLite\n\n### We love markdown!\n\nType your Markdown here...';
  String _lastSavedContent = '# Welcome to MarkLite\n\n### We love markdown!\n\nType your Markdown here...';
  bool _isViewMode = true;
  final FocusNode _textFieldFocusNode = FocusNode();
  final FileService _fileService = FileService();
  final DialogService _dialogService = DialogService();
  Timer? _debounceTimer;
  List<
    int
  >
  _searchMatches = [];
  int _currentMatchIndex = -1;
  String _lastSearchQuery = '';
  final ValueNotifier<
    CursorPosition
  >
  _cursorPosition = ValueNotifier(
    const CursorPosition(
      1,
      1,
    ),
  );
  final ValueNotifier<
    bool
  >
  _isInsertMode = ValueNotifier(
    true,
  );
  final ValueNotifier<
    bool
  >
  _isCapsLockOn = ValueNotifier(
    false,
  );
  final ValueNotifier<
    DocumentStats
  >
  _documentStats = ValueNotifier(
    const DocumentStats(
      0,
      0,
    ),
  );
  bool _isProcessingShortcut = false;

  @override
  void initState() {
    super.initState();

    windowManager.setTitle(
      'MarkLite',
    );

    RawKeyboard.instance.addListener(
      _handleKeyEvent,
    );

    final args = Platform.executableArguments;
    if (args.isNotEmpty &&
        args.first.endsWith(
          '.md',
        )) {
      _fileService
          .loadFileFromPath(
            args.first,
          )
          .then(
            (
              result,
            ) {
              result.fold(
                (
                  error,
                ) => _dialogService.showError(
                  context,
                  error,
                ),
                (
                  data,
                ) => _updateState(
                  data.content,
                  data.file,
                  newFile: false,
                ),
              );
            },
          );
    }

    _updateDocumentStats();
    _controller.addListener(
      _onControllerChanged,
    );
  }

  @override
  void dispose() {
    _debounceTimer?.cancel();
    _controller.dispose();
    _textFieldFocusNode.dispose();
    _cursorPosition.dispose();
    _isInsertMode.dispose();
    _isCapsLockOn.dispose();
    _documentStats.dispose();
    RawKeyboard.instance.removeListener(
      _handleKeyEvent,
    );
    super.dispose();
  }

  /// Converts a CodeLinePosition to a character offset.
  int _positionToOffset(
    CodeLinePosition position,
  ) {
    int offset = 0;
    final lines = _controller.codeLines;
    for (
      int i = 0;
      i <
              position.index &&
          i <
              lines.length;
      i++
    ) {
      offset +=
          lines[i].text.length +
          1; // +1 for newline
    }
    offset += position.offset.toInt();
    return offset;
  }

  /// Converts a character offset to a CodeLinePosition.
  CodeLinePosition _offsetToPosition(
    int charOffset,
  ) {
    final lines = _controller.codeLines;
    int currentOffset = 0;
    for (
      int i = 0;
      i <
          lines.length;
      i++
    ) {
      final lineLength =
          lines[i].text.length +
          1; // +1 for newline
      if (currentOffset +
              lineLength >
          charOffset) {
        return CodeLinePosition(
          index: i,
          offset:
              charOffset -
              currentOffset,
        );
      }
      currentOffset += lineLength;
    }
    // If offset is beyond the text, return the last position
    return CodeLinePosition(
      index:
          lines.length -
          1,
      offset: lines.last.text.length,
    );
  }

  /// Handles raw keyboard events to detect Caps Lock and Insert key presses.
  void _handleKeyEvent(
    RawKeyEvent event,
  ) {
    if (event
        is RawKeyDownEvent) {
      if (event.logicalKey ==
          LogicalKeyboardKey.capsLock) {
        _isCapsLockOn.value = !_isCapsLockOn.value;
      } else if (event.logicalKey ==
          LogicalKeyboardKey.insert) {
        _isInsertMode.value = !_isInsertMode.value;
      }
    }
  }

  /// Handles changes to the controller (text or selection).
  void _onControllerChanged() {
    _updateCursorPosition();
    _updateDocumentStats();

    _debounceTimer?.cancel();
    _debounceTimer = Timer(
      const Duration(
        milliseconds: 300,
      ),
      () {
        setState(
          () {
            _markdownText = _controller.text;
            _searchMatches.clear();
            _currentMatchIndex = -1;
            _lastSearchQuery = '';
          },
        );
      },
    );
  }

  /// Updates the cursor position (row, column) based on the current selection.
  void _updateCursorPosition() {
    final text = _controller.text;
    final selection = _controller.selection;

    // Check if text is empty or selection indices are invalid
    if (text.isEmpty ||
        selection.baseIndex <
            0 ||
        selection.baseOffset <
            0) {
      _cursorPosition.value = const CursorPosition(
        1,
        1,
      );
      return;
    }

    final position = CodeLinePosition(
      index: selection.baseIndex,
      offset: selection.baseOffset,
    );
    final offset = _positionToOffset(
      position,
    );
    if (offset <
            0 ||
        offset >
            text.length) {
      _cursorPosition.value = const CursorPosition(
        1,
        1,
      );
      return;
    }

    final lines = text
        .substring(
          0,
          offset,
        )
        .split(
          '\n',
        );
    final row = lines.length;
    final column = lines.isEmpty
        ? 1
        : lines.last.length +
              1;

    _cursorPosition.value = CursorPosition(
      row,
      column,
    );
  }

  /// Updates the document stats (word and character count).
  void _updateDocumentStats() {
    final text = _controller.text;
    final charCount = text.length;
    final wordCount =
        text
            .trim()
            .isEmpty
        ? 0
        : text
              .trim()
              .split(
                RegExp(
                  r'\s+',
                ),
              )
              .length;
    _documentStats.value = DocumentStats(
      wordCount,
      charCount,
    );
  }

  /// Updates state with new content and file, and sets window title.
  void _updateState(
    String content,
    File? file, {
    required bool newFile,
  }) {
    setState(
      () {
        _controller.text = content;
        _markdownText = content;
        _lastSavedContent = content;
        _fileService.setCurrentFile(
          file,
        );
        windowManager.setTitle(
          file !=
                  null
              ? 'MarkLite - ${file.path}'
              : 'MarkLite',
        );
        if (newFile) {
          _isViewMode = false;
        }
        _searchMatches.clear();
        _currentMatchIndex = -1;
        _lastSearchQuery = '';
      },
    );
    _updateCursorPosition();
    _updateDocumentStats();
  }

  /// Toggles between view and edit modes.
  void _toggleMode() {
    setState(
      () {
        _isViewMode = !_isViewMode;
        if (_isViewMode) {
          _searchMatches.clear();
          _currentMatchIndex = -1;
          _lastSearchQuery = '';
        }
      },
    );
    _updateCursorPosition();
  }

  /// Initiates a search for the given query.
  void _findText(
    String query,
    Function(
      int,
    )
    onSearchComplete,
  ) {
    if (query.isEmpty) {
      _dialogService.showError(
        context,
        'Please enter a search string.',
      );
      return;
    }

    setState(
      () {
        _searchMatches.clear();
        _currentMatchIndex = -1;
        _lastSearchQuery = query;

        String text = _controller.text;
        int index = 0;
        while (index <
            text.length) {
          index = text.indexOf(
            query,
            index,
          );
          if (index ==
              -1)
            break;
          _searchMatches.add(
            index,
          );
          index += query.length;
        }

        if (_searchMatches.isEmpty) {
          _dialogService.showError(
            context,
            'No matches found for "$query".',
          );
          onSearchComplete(
            0,
          );
          return;
        }

        _currentMatchIndex = 0;
        _highlightMatch();
        onSearchComplete(
          _searchMatches.length,
        );
      },
    );
  }

  /// Moves to the next search match.
  void _findNext() {
    setState(
      () {
        if (_currentMatchIndex <
            _searchMatches.length -
                1) {
          _currentMatchIndex++;
          _highlightMatch();
        }
      },
    );
  }

  /// Highlights the current search match.
  void _highlightMatch() {
    if (_currentMatchIndex <
            0 ||
        _currentMatchIndex >=
            _searchMatches.length)
      return;

    int start = _searchMatches[_currentMatchIndex];
    int end =
        start +
        _lastSearchQuery.length;

    if (!_isViewMode) {
      final startPos = _offsetToPosition(
        start,
      );
      final endPos = _offsetToPosition(
        end,
      );
      _controller.selection = CodeLineSelection(
        baseIndex: startPos.index,
        baseOffset: startPos.offset,
        extentIndex: endPos.index,
        extentOffset: endPos.offset,
      );
      _textFieldFocusNode.requestFocus();
      _onControllerChanged();
    }
    _updateCursorPosition();
  }

  /// Handles text changes in the editor, implementing overwrite mode if Insert is off.
  void _onTextFieldChanged() {
    if (_isInsertMode.value) {
      _onControllerChanged();
      return;
    }

    final selection = _controller.selection;
    final text = _controller.text;

    // Check for invalid selection
    if (text.isEmpty ||
        selection.baseIndex <
            0 ||
        selection.baseOffset <
            0) {
      return;
    }

    final position = CodeLinePosition(
      index: selection.baseIndex,
      offset: selection.baseOffset,
    );
    final offset = _positionToOffset(
      position,
    );
    if (offset <
            0 ||
        offset >=
            text.length) {
      return;
    }

    _onControllerChanged();

    // Adjust the selection to prevent the cursor from moving forward in overwrite mode
    final newPosition = _offsetToPosition(
      offset,
    );
    _controller.selection = CodeLineSelection(
      baseIndex: newPosition.index,
      baseOffset: newPosition.offset,
      extentIndex: newPosition.index,
      extentOffset: newPosition.offset,
    );
  }

  /// Checks for unsaved changes and prompts the user if necessary.
  Future<
    bool
  >
  _checkUnsavedChanges(
    String action,
  ) async {
    if (_controller.text ==
        _lastSavedContent) {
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
    );

    // Proceed if the user chooses "Save" (after saving) or "Discard"
    return result ==
            UnsavedChangesAction.save ||
        result ==
            UnsavedChangesAction.discard;
  }

  /// Moves the cursor to the specified line number.
  void _goToLine(
    int lineNumber,
  ) {
    final text = _controller.text;
    final lines = text.split(
      '\n',
    );
    if (lineNumber <
            1 ||
        lineNumber >
            lines.length) {
      _dialogService.showError(
        context,
        'Line number out of range.',
      );
      return;
    }

    int offset = 0;
    for (
      int i = 0;
      i <
          lineNumber -
              1;
      i++
    ) {
      offset +=
          lines[i].length +
          1;
    }

    final position = _offsetToPosition(
      offset,
    );
    _controller.selection = CodeLineSelection(
      baseIndex: position.index,
      baseOffset: position.offset,
      extentIndex: position.index,
      extentOffset: position.offset,
    );
    _textFieldFocusNode.requestFocus();
    _onControllerChanged();
    _updateCursorPosition();
  }

  @override
  Widget build(
    BuildContext context,
  ) {
    return RawKeyboardListener(
      focusNode: FocusNode(),
      autofocus: true,
      onKey:
          (
            RawKeyEvent event,
          ) {
            if (event
                is RawKeyDownEvent) {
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
              );
              Future.delayed(
                const Duration(
                  milliseconds: 100,
                ),
                () {
                  _isProcessingShortcut = false;
                },
              );
            }
          },
      child: Scaffold(
        body: Column(
          children: [
            Container(
              color: Colors.grey[200],
              padding: const EdgeInsets.symmetric(
                horizontal: 8.0,
                vertical: 4.0,
              ),
              child: ToolbarWidget(
                isViewMode: _isViewMode,
                hasSelection:
                    !_isViewMode &&
                    !_controller.selection.isCollapsed,
                onNew: _newFile,
                onOpen: _openFile,
                onSave: _saveFile,
                onSaveAs: _saveAsFile,
                onQuit: _quitApp,
                onCut: () => _Shortcuts.cut(
                  _controller,
                ),
                onCopy: () => _Shortcuts.copy(
                  _controller,
                ),
                onPaste: () => _Shortcuts.paste(
                  _controller,
                ),
                onFind: _showFindDialog,
                onGoToLine: _showGoToLineDialog,
                onAbout: _showAboutDialog,
                onToggleMode: _toggleMode,
              ),
            ),
            Expanded(
              child: _isViewMode
                  ? _buildPreview()
                  : _buildEditor(),
            ),
            if (!_isViewMode)
              StatusBarWidget(
                cursorPosition: _cursorPosition,
                isInsertMode: _isInsertMode,
                isCapsLockOn: _isCapsLockOn,
                documentStats: _documentStats,
              ),
          ],
        ),
      ),
    );
  }

  /// Builds the Markdown editor widget using CodeEditor.
  Widget _buildEditor() => Padding(
    padding: const EdgeInsets.all(
      8.0,
    ),
    child: Container(
      padding: const EdgeInsets.all(
        8.0,
      ),
      decoration: BoxDecoration(
        border: Border.all(
          color: Colors.black,
        ),
        borderRadius: BorderRadius.circular(
          4.0,
        ),
      ),
      child: CodeEditor(
        focusNode: _textFieldFocusNode,
        controller: _controller,
        style: CodeEditorStyle(
          fontSize: 16,
          textColor: Colors.black,
          cursorColor: Colors.black,
          selectionColor: Colors.grey,
          codeTheme: CodeHighlightTheme(
            languages: {
              'markdown': CodeHighlightThemeMode(
                mode: langMarkdown,
              ),
            },
            theme: atomOneLightTheme,
          ),
        ),
        indicatorBuilder:
            (
              context,
              editingController,
              chunkController,
              notifier,
            ) {
              return Row(
                children: [
                  DefaultCodeLineNumber(
                    controller: editingController,
                    notifier: notifier,
                  ),
                  DefaultCodeChunkIndicator(
                    width: 20,
                    controller: chunkController,
                    notifier: notifier,
                  ),
                ],
              );
            },
        wordWrap: false,
        onChanged:
            (
              _,
            ) {
              _onTextFieldChanged();
            },
      ),
    ),
  );

  /// Builds the Markdown preview widget.
  Widget _buildPreview() => Padding(
    padding: const EdgeInsets.all(
      8.0,
    ),
    child: Markdown(
      data: _markdownText,
      padding: const EdgeInsets.all(
        8.0,
      ),
      styleSheet: MarkdownStyleSheet(
        p: const TextStyle(
          fontSize: 16,
        ),
        h1: const TextStyle(
          fontSize: 32,
          fontWeight: FontWeight.bold,
        ),
        h2: const TextStyle(
          fontSize: 24,
          fontWeight: FontWeight.bold,
        ),
        h3: const TextStyle(
          fontSize: 20,
          fontWeight: FontWeight.bold,
        ),
        code: const TextStyle(
          fontFamily: 'monospace',
          backgroundColor: Colors.black12,
        ),
      ),
    ),
  );

  /// Prompts to create a new file, clearing content and switching to edit mode.
  void _newFile() async {
    if (await _checkUnsavedChanges(
      'creating a new file',
    )) {
      _dialogService.showConfirmation(
        context,
        title: 'New File',
        message: 'This will clear the current Markdown content. Proceed?',
        onConfirm: () {
          _updateState(
            '',
            null,
            newFile: true,
          );
          Navigator.of(
            context,
          ).pop();
        },
      );
    }
  }

  /// Opens a Markdown file via file picker.
  void _openFile() async {
    if (await _checkUnsavedChanges(
      'opening a file',
    )) {
      _fileService.openFile().then(
        (
          result,
        ) {
          result.fold(
            (
              error,
            ) => _dialogService.showError(
              context,
              error,
            ),
            (
              data,
            ) => _updateState(
              data.content,
              data.file,
              newFile: false,
            ),
          );
        },
      );
    }
  }

  /// Saves the current content to the associated file or prompts for Save As.
  void _saveFile() {
    _fileService
        .saveFile(
          _controller.text,
        )
        .then(
          (
            result,
          ) {
            result.fold(
              (
                error,
              ) => _dialogService.showError(
                context,
                error,
              ),
              (
                file,
              ) {
                if (file !=
                    null) {
                  _updateState(
                    _controller.text,
                    file,
                    newFile: false,
                  );
                } else {
                  _saveAsFile();
                }
              },
            );
          },
        );
  }

  /// Prompts to save the current content to a new file.
  void _saveAsFile() {
    _fileService
        .saveAsFile(
          _controller.text,
        )
        .then(
          (
            result,
          ) {
            result.fold(
              (
                error,
              ) => _dialogService.showError(
                context,
                error,
              ),
              (
                file,
              ) {
                if (file !=
                    null) {
                  _updateState(
                    _controller.text,
                    file,
                    newFile: false,
                  );
                }
              },
            );
          },
        );
  }

  /// Quits the application.
  void _quitApp() async {
    if (await _checkUnsavedChanges(
      'quitting',
    )) {
      SystemNavigator.pop();
    }
  }

  /// Shows the About dialog.
  void _showAboutDialog() {
    _dialogService.showAbout(
      context,
    );
  }

  /// Shows the Find dialog.
  void _showFindDialog() {
    if (!_isViewMode) {
      _dialogService.showFindDialog(
        context,
        _findText,
        _findNext,
      );
    }
  }

  /// Shows the Go to Line dialog.
  void _showGoToLineDialog() {
    if (!_isViewMode) {
      _dialogService.showGoToLineDialog(
        context,
        _goToLine,
      );
    }
  }
}

/// Data class to hold cursor position (row, column).
class CursorPosition {
  final int row;
  final int column;

  const CursorPosition(
    this.row,
    this.column,
  );
}

/// Data class to hold document stats (word and character count).
class DocumentStats {
  final int wordCount;
  final int charCount;

  const DocumentStats(
    this.wordCount,
    this.charCount,
  );
}

/// Widget for displaying the status bar with Insert, Caps Lock, stats, and cursor position.
class StatusBarWidget
    extends
        StatelessWidget {
  final ValueNotifier<
    CursorPosition
  >
  cursorPosition;
  final ValueNotifier<
    bool
  >
  isInsertMode;
  final ValueNotifier<
    bool
  >
  isCapsLockOn;
  final ValueNotifier<
    DocumentStats
  >
  documentStats;

  const StatusBarWidget({
    super.key,
    required this.cursorPosition,
    required this.isInsertMode,
    required this.isCapsLockOn,
    required this.documentStats,
  });

  @override
  Widget build(
    BuildContext context,
  ) {
    return Container(
      width: double.infinity,
      height: 24,
      color: Colors.grey[200],
      padding: const EdgeInsets.symmetric(
        horizontal: 8.0,
      ),
      child: Row(
        children: [
          ValueListenableBuilder<
            bool
          >(
            valueListenable: isInsertMode,
            builder:
                (
                  context,
                  insertMode,
                  child,
                ) {
                  return Text(
                    'INS: ${insertMode ? 'On' : 'Off'}',
                    style: const TextStyle(
                      fontSize: 12,
                      color: Colors.black,
                    ),
                  );
                },
          ),
          const SizedBox(
            width: 16,
          ),
          ValueListenableBuilder<
            bool
          >(
            valueListenable: isCapsLockOn,
            builder:
                (
                  context,
                  capsLockOn,
                  child,
                ) {
                  return Text(
                    'CAP: ${capsLockOn ? 'On' : 'Off'}',
                    style: const TextStyle(
                      fontSize: 12,
                      color: Colors.black,
                    ),
                  );
                },
          ),
          const SizedBox(
            width: 16,
          ),
          ValueListenableBuilder<
            DocumentStats
          >(
            valueListenable: documentStats,
            builder:
                (
                  context,
                  stats,
                  child,
                ) {
                  return Text(
                    'Words: ${stats.wordCount}, Chars: ${stats.charCount}',
                    style: const TextStyle(
                      fontSize: 12,
                      color: Colors.black,
                    ),
                  );
                },
          ),
          const Spacer(),
          ValueListenableBuilder<
            CursorPosition
          >(
            valueListenable: cursorPosition,
            builder:
                (
                  context,
                  position,
                  child,
                ) {
                  return Text(
                    'Row: ${position.row}, Col: ${position.column}',
                    style: const TextStyle(
                      fontSize: 12,
                      color: Colors.black,
                    ),
                  );
                },
          ),
        ],
      ),
    );
  }
}

/// Custom Markdown builder for highlighting search matches (not used since search is disabled in view mode).
class SearchHighlightBuilder
    extends
        MarkdownElementBuilder {
  final int currentMatchIndex;
  final List<
    int
  >
  searchMatches;
  final String searchQuery;

  SearchHighlightBuilder({
    required this.currentMatchIndex,
    required this.searchMatches,
    required this.searchQuery,
  });

  @override
  Widget? visitText(
    md.Text text,
    TextStyle? style,
  ) {
    final content = text.textContent;
    if (currentMatchIndex <
            0 ||
        currentMatchIndex >=
            searchMatches.length ||
        searchQuery.isEmpty) {
      return Text(
        content,
        style: style,
      );
    }

    int start = searchMatches[currentMatchIndex];
    int end =
        start +
        searchQuery.length;

    List<
      InlineSpan
    >
    spans = [];
    int currentPos = 0;

    while (currentPos <
        content.length) {
      if (currentPos ==
          start) {
        spans.add(
          TextSpan(
            text: content.substring(
              start,
              end,
            ),
            style: style?.copyWith(
              backgroundColor: Colors.yellow,
            ),
          ),
        );
        currentPos = end;
      } else {
        int nextEnd =
            currentPos <
                start
            ? start
            : content.length;
        spans.add(
          TextSpan(
            text: content.substring(
              currentPos,
              nextEnd,
            ),
            style: style,
          ),
        );
        currentPos = nextEnd;
      }
    }

    return RichText(
      text: TextSpan(
        children: spans,
      ),
    );
  }
}

/// Service for handling file operations.
class FileService {
  File? _currentFile;

  File? get currentFile => _currentFile;

  void setCurrentFile(
    File? file,
  ) => _currentFile = file;

  Future<
    Either<
      String,
      FileData
    >
  >
  openFile() async {
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: [
          'md',
        ],
        dialogTitle: 'Open Markdown File',
      );
      if (result ==
              null ||
          result.files.single.path ==
              null) {
        return const Right(
          FileData(
            '',
            null,
          ),
        );
      }
      final file = File(
        result.files.single.path!,
      );
      final content = await file.readAsString();
      return Right(
        FileData(
          content,
          file,
        ),
      );
    } catch (
      e
    ) {
      return Left(
        'Failed to open file: $e',
      );
    }
  }

  Future<
    Either<
      String,
      File?
    >
  >
  saveFile(
    String content,
  ) async {
    if (_currentFile ==
        null) {
      return const Right(
        null,
      );
    }
    try {
      await _currentFile!.writeAsString(
        content,
      );
      return Right(
        _currentFile,
      );
    } catch (
      e
    ) {
      return Left(
        'Failed to save file: $e',
      );
    }
  }

  Future<
    Either<
      String,
      File?
    >
  >
  saveAsFile(
    String content,
  ) async {
    try {
      final outputPath = await FilePicker.platform.saveFile(
        dialogTitle: 'Save Markdown File',
        fileName: 'document.md',
        allowedExtensions: [
          'md',
        ],
        type: FileType.custom,
      );
      if (outputPath ==
          null) {
        return const Right(
          null,
        );
      }
      final file = File(
        outputPath,
      );
      await file.writeAsString(
        content,
      );
      return Right(
        file,
      );
    } catch (
      e
    ) {
      return Left(
        'Failed to save file: $e',
      );
    }
  }

  Future<
    Either<
      String,
      FileData
    >
  >
  loadFileFromPath(
    String filePath,
  ) async {
    try {
      final file = File(
        filePath,
      );
      if (await file.exists()) {
        final content = await file.readAsString();
        return Right(
          FileData(
            content,
            file,
          ),
        );
      }
      return Left(
        'File not found: $filePath',
      );
    } catch (
      e
    ) {
      return Left(
        'Failed to open file: $e',
      );
    }
  }
}

/// Data class for file content and associated file.
class FileData {
  final String content;
  final File? file;

  const FileData(
    this.content,
    this.file,
  );
}

/// Enum to represent the user's choice in the unsaved changes dialog.
enum UnsavedChangesAction {
  save,
  discard,
  cancel,
}

/// Service for showing dialogs.
class DialogService {
  static final _blackButtonStyle = ButtonStyle(
    foregroundColor: WidgetStateProperty.all(
      Colors.black,
    ),
    side: WidgetStateProperty.all(
      const BorderSide(
        color: Colors.black,
      ),
    ),
  );

  void showError(
    BuildContext context,
    String message,
  ) {
    showDialog(
      context: context,
      builder:
          (
            context,
          ) => AlertDialog(
            title: const Text(
              'Error',
            ),
            content: Text(
              message,
            ),
            actions: [
              TextButton(
                style: _blackButtonStyle,
                onPressed: () => Navigator.of(
                  context,
                ).pop(),
                child: const Text(
                  'OK',
                ),
              ),
            ],
          ),
    );
  }

  void showConfirmation(
    BuildContext context, {
    required String title,
    required String message,
    required VoidCallback onConfirm,
  }) {
    showDialog(
      context: context,
      builder:
          (
            context,
          ) => AlertDialog(
            title: Text(
              title,
            ),
            content: Text(
              message,
            ),
            actions: [
              TextButton(
                style: _blackButtonStyle,
                onPressed: onConfirm,
                child: const Text(
                  'OK',
                ),
              ),
              TextButton(
                style: _blackButtonStyle,
                onPressed: () => Navigator.of(
                  context,
                ).pop(),
                child: const Text(
                  'Cancel',
                ),
              ),
            ],
          ),
    );
  }

  void showAbout(
    BuildContext context,
  ) {
    showDialog(
      context: context,
      builder:
          (
            context,
          ) => AlertDialog(
            title: const Text(
              'About MarkLite',
            ),
            content: SizedBox(
              width: 300,
              height: 140,
              child: Markdown(
                data:
                    '''
**MarkLite**  
Lightweight Markdown Viewer/Editor  
Version: 1.0.0  
Author: Mike Chilson  
Email: [emailem@mikechilson.com](mailto:emailem@mikechilson.com?subject=MarkLite%20Support)  
Web: [https://marklite.app](https://marklite.app)  
Copyright ${DateTime.now().year}, Mike Chilson
            ''',
                padding: EdgeInsets.zero,
              ),
            ),
            actions: [
              TextButton(
                style: _blackButtonStyle,
                onPressed: () => Navigator.of(
                  context,
                ).pop(),
                child: const Text(
                  'OK',
                ),
              ),
            ],
          ),
    );
  }

  void showFindDialog(
    BuildContext context,
    void Function(
      String,
      Function(
        int,
      ),
    )
    onFind,
    VoidCallback onFindNext,
  ) {
    showDialog(
      context: context,
      builder:
          (
            context,
          ) => _FindDialog(
            onFind: onFind,
            onFindNext: onFindNext,
            blackButtonStyle: _blackButtonStyle,
          ),
    );
  }

  Future<
    UnsavedChangesAction
  >
  showUnsavedChangesDialog(
    BuildContext context, {
    required String action,
    required VoidCallback onSave,
    required VoidCallback onSaveAs,
    required void Function(
      String,
      File?, {
      required bool newFile,
    })
    updateState,
    required FileService fileService,
    required String content,
  }) async {
    final result =
        await showDialog<
          UnsavedChangesAction
        >(
          context: context,
          builder:
              (
                context,
              ) => AlertDialog(
                title: const Text(
                  'Unsaved Changes',
                ),
                content: Text(
                  'You have unsaved changes. Save before $action?',
                ),
                actions: [
                  TextButton(
                    style: _blackButtonStyle,
                    onPressed: () {
                      Navigator.of(
                        context,
                      ).pop(
                        UnsavedChangesAction.save,
                      );
                    },
                    child: const Text(
                      'Save',
                    ),
                  ),
                  TextButton(
                    style: _blackButtonStyle,
                    onPressed: () {
                      Navigator.of(
                        context,
                      ).pop(
                        UnsavedChangesAction.discard,
                      );
                    },
                    child: const Text(
                      'Discard',
                    ),
                  ),
                  TextButton(
                    style: _blackButtonStyle,
                    onPressed: () {
                      Navigator.of(
                        context,
                      ).pop(
                        UnsavedChangesAction.cancel,
                      );
                    },
                    child: const Text(
                      'Cancel',
                    ),
                  ),
                ],
              ),
        );

    if (result ==
        UnsavedChangesAction.save) {
      await fileService
          .saveFile(
            content,
          )
          .then(
            (
              result,
            ) {
              result.fold(
                (
                  error,
                ) => showError(
                  context,
                  error,
                ),
                (
                  file,
                ) {
                  if (file !=
                      null) {
                    updateState(
                      content,
                      file,
                      newFile: false,
                    );
                  } else {
                    onSaveAs();
                  }
                },
              );
            },
          );
    }

    return result ??
        UnsavedChangesAction.cancel;
  }

  void showGoToLineDialog(
    BuildContext context,
    void Function(
      int,
    )
    onGoToLine,
  ) {
    showDialog(
      context: context,
      builder:
          (
            context,
          ) => _GoToLineDialog(
            onGoToLine: onGoToLine,
            blackButtonStyle: _blackButtonStyle,
          ),
    );
  }
}

/// Dialog for entering a search string.
class _FindDialog
    extends
        StatefulWidget {
  final void Function(
    String,
    Function(
      int,
    ),
  )
  onFind;
  final VoidCallback onFindNext;
  final ButtonStyle blackButtonStyle;

  const _FindDialog({
    required this.onFind,
    required this.onFindNext,
    required this.blackButtonStyle,
  });

  @override
  State<
    _FindDialog
  >
  createState() => _FindDialogState();
}

class _FindDialogState
    extends
        State<
          _FindDialog
        > {
  final TextEditingController _searchController = TextEditingController();
  int _matchCount = 0;
  bool _hasSearched = false;

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  void _performSearch() {
    widget.onFind(
      _searchController.text,
      (
        count,
      ) {
        setState(
          () {
            _matchCount = count;
            _hasSearched = true;
          },
        );
      },
    );
  }

  @override
  Widget build(
    BuildContext context,
  ) {
    return AlertDialog(
      title: const Text(
        'Find',
      ),
      content: SizedBox(
        width: 300,
        child: Theme(
          data:
              Theme.of(
                context,
              ).copyWith(
                textSelectionTheme: const TextSelectionThemeData(
                  cursorColor: Colors.black,
                  selectionColor: Colors.grey,
                  selectionHandleColor: Colors.black,
                ),
              ),
          child: TextField(
            controller: _searchController,
            style: const TextStyle(
              color: Colors.black,
            ),
            cursorColor: Colors.black,
            decoration: const InputDecoration(
              hintText: 'Enter search string',
              border: OutlineInputBorder(
                borderSide: BorderSide(
                  color: Colors.black,
                ),
              ),
              focusedBorder: OutlineInputBorder(
                borderSide: BorderSide(
                  color: Colors.black,
                ),
              ),
              enabledBorder: OutlineInputBorder(
                borderSide: BorderSide(
                  color: Colors.black,
                ),
              ),
            ),
            onSubmitted:
                (
                  _,
                ) => _performSearch(),
          ),
        ),
      ),
      actions: [
        TextButton(
          style: widget.blackButtonStyle,
          onPressed: _performSearch,
          child: const Text(
            'Find',
          ),
        ),
        TextButton(
          style: widget.blackButtonStyle,
          onPressed:
              _hasSearched &&
                  _matchCount >
                      1
              ? widget.onFindNext
              : null,
          child: const Text(
            'Find Next',
          ),
        ),
        TextButton(
          style: widget.blackButtonStyle,
          onPressed: () => Navigator.of(
            context,
          ).pop(),
          child: const Text(
            'Cancel',
          ),
        ),
      ],
    );
  }
}

/// Dialog for entering a line number to go to.
class _GoToLineDialog
    extends
        StatefulWidget {
  final void Function(
    int,
  )
  onGoToLine;
  final ButtonStyle blackButtonStyle;

  const _GoToLineDialog({
    required this.onGoToLine,
    required this.blackButtonStyle,
  });

  @override
  State<
    _GoToLineDialog
  >
  createState() => _GoToLineDialogState();
}

class _GoToLineDialogState
    extends
        State<
          _GoToLineDialog
        > {
  final TextEditingController _lineController = TextEditingController();

  @override
  void dispose() {
    _lineController.dispose();
    super.dispose();
  }

  void _performGoToLine() {
    final lineNumber = int.tryParse(
      _lineController.text,
    );
    if (lineNumber !=
        null) {
      widget.onGoToLine(
        lineNumber,
      );
      Navigator.of(
        context,
      ).pop();
    } else {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(
        const SnackBar(
          content: Text(
            'Please enter a valid line number.',
          ),
        ),
      );
    }
  }

  @override
  Widget build(
    BuildContext context,
  ) {
    return AlertDialog(
      title: const Text(
        'Go to Line',
      ),
      content: SizedBox(
        width: 300,
        child: Theme(
          data:
              Theme.of(
                context,
              ).copyWith(
                textSelectionTheme: const TextSelectionThemeData(
                  cursorColor: Colors.black,
                  selectionColor: Colors.grey,
                  selectionHandleColor: Colors.black,
                ),
              ),
          child: TextField(
            controller: _lineController,
            keyboardType: TextInputType.number,
            style: const TextStyle(
              color: Colors.black,
            ),
            cursorColor: Colors.black,
            decoration: const InputDecoration(
              hintText: 'Enter line number',
              border: OutlineInputBorder(
                borderSide: BorderSide(
                  color: Colors.black,
                ),
              ),
              focusedBorder: OutlineInputBorder(
                borderSide: BorderSide(
                  color: Colors.black,
                ),
              ),
              enabledBorder: OutlineInputBorder(
                borderSide: BorderSide(
                  color: Colors.black,
                ),
              ),
            ),
            onSubmitted:
                (
                  _,
                ) => _performGoToLine(),
          ),
        ),
      ),
      actions: [
        TextButton(
          style: widget.blackButtonStyle,
          onPressed: _performGoToLine,
          child: const Text(
            'Go',
          ),
        ),
        TextButton(
          style: widget.blackButtonStyle,
          onPressed: () => Navigator.of(
            context,
          ).pop(),
          child: const Text(
            'Cancel',
          ),
        ),
      ],
    );
  }
}

/// Widget for the toolbar with action buttons.
class ToolbarWidget
    extends
        StatelessWidget {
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
  });

  @override
  Widget build(
    BuildContext context,
  ) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.start,
      children: [
        IconButton(
          icon: const Icon(
            Icons.add,
          ),
          color: Colors.black,
          tooltip: 'New (Ctrl+N)',
          onPressed: onNew,
        ),
        IconButton(
          icon: const Icon(
            Icons.folder_open,
          ),
          color: Colors.black,
          tooltip: 'Open (Ctrl+O)',
          onPressed: onOpen,
        ),
        IconButton(
          icon: const Icon(
            Icons.save,
          ),
          color: Colors.black,
          tooltip: 'Save (Ctrl+S)',
          onPressed: onSave,
        ),
        IconButton(
          icon: const Icon(
            Icons.save_as,
          ),
          color: Colors.black,
          tooltip: 'Save As (Ctrl+Shift+S)',
          onPressed: onSaveAs,
        ),
        IconButton(
          icon: const Icon(
            Icons.exit_to_app,
          ),
          color: Colors.black,
          tooltip: 'Quit (Ctrl+Q)',
          onPressed: onQuit,
        ),
        const SizedBox(
          width: 8.0,
        ),
        IconButton(
          icon: const Icon(
            Icons.content_cut,
          ),
          color: Colors.black,
          tooltip: 'Cut (Ctrl+X)',
          onPressed: isViewMode
              ? null
              : (hasSelection
                    ? onCut
                    : null),
        ),
        IconButton(
          icon: const Icon(
            Icons.content_copy,
          ),
          color: Colors.black,
          tooltip: 'Copy (Ctrl+C)',
          onPressed: isViewMode
              ? null
              : (hasSelection
                    ? onCopy
                    : null),
        ),
        IconButton(
          icon: const Icon(
            Icons.content_paste,
          ),
          color: Colors.black,
          tooltip: 'Paste (Ctrl+V)',
          onPressed: isViewMode
              ? null
              : onPaste,
        ),
        IconButton(
          icon: const Icon(
            Icons.search,
          ),
          color: Colors.black,
          tooltip: 'Find (Ctrl+F)',
          onPressed: isViewMode
              ? null
              : onFind,
        ),
        IconButton(
          icon: const Icon(
            Icons.format_line_spacing,
          ),
          color: Colors.black,
          tooltip: 'Go to Line (Ctrl+G)',
          onPressed: isViewMode
              ? null
              : onGoToLine,
        ),
        const SizedBox(
          width: 8.0,
        ),
        IconButton(
          icon: const Icon(
            Icons.help,
          ),
          color: Colors.black,
          tooltip: 'About (F1)',
          onPressed: onAbout,
        ),
        const Spacer(),
        TextButton.icon(
          icon: Icon(
            isViewMode
                ? Icons.edit
                : Icons.visibility,
            size: 24,
            color: Colors.black,
          ),
          label: Text(
            isViewMode
                ? 'Edit'
                : 'View',
            style: const TextStyle(
              fontSize: 14,
              color: Colors.black,
            ),
          ),
          style: TextButton.styleFrom(
            padding: const EdgeInsets.symmetric(
              horizontal: 12.0,
              vertical: 8.0,
            ),
            side: BorderSide(
              color: Colors.black,
            ),
            iconColor: Colors.black,
            textStyle: const TextStyle(
              color: Colors.black,
            ),
          ),
          onPressed: onToggleMode,
        ),
      ],
    );
  }
}

/// Utility class for handling keyboard shortcuts.
class _Shortcuts {
  static const Map<
    SingleActivator,
    VoidCallback
  >
  _shortcutActions = {
    SingleActivator(
      LogicalKeyboardKey.keyN,
      control: true,
    ): _newFileAction,
    SingleActivator(
      LogicalKeyboardKey.keyO,
      control: true,
    ): _openFileAction,
    SingleActivator(
      LogicalKeyboardKey.keyS,
      control: true,
    ): _saveFileAction,
    SingleActivator(
      LogicalKeyboardKey.keyS,
      control: true,
      shift: true,
    ): _saveAsFileAction,
    SingleActivator(
      LogicalKeyboardKey.keyQ,
      control: true,
    ): _quitAction,
    SingleActivator(
      LogicalKeyboardKey.keyX,
      control: true,
    ): _cutAction,
    SingleActivator(
      LogicalKeyboardKey.keyC,
      control: true,
    ): _copyAction,
    SingleActivator(
      LogicalKeyboardKey.keyV,
      control: true,
    ): _pasteAction,
    SingleActivator(
      LogicalKeyboardKey.keyF,
      control: true,
    ): _findAction,
    SingleActivator(
      LogicalKeyboardKey.f1,
    ): _showAboutAction,
    SingleActivator(
      LogicalKeyboardKey.keyG,
      control: true,
    ): _goToLineAction,
  };

  static void handleShortcut(
    LogicalKeyboardKey eventKey,
    Set<
      LogicalKeyboardKey
    >
    keys,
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
  ) {
    final allKeys = {
      ...keys,
      eventKey,
    };
    final isShiftPressed =
        allKeys.contains(
          LogicalKeyboardKey.shiftLeft,
        ) ||
        allKeys.contains(
          LogicalKeyboardKey.shiftRight,
        );

    for (var entry in _shortcutActions.entries) {
      final shortcut = entry.key;
      final action = entry.value;

      final hasTrigger = allKeys.contains(
        shortcut.trigger,
      );
      final hasControl =
          !shortcut.control ||
          allKeys.contains(
            LogicalKeyboardKey.controlLeft,
          ) ||
          allKeys.contains(
            LogicalKeyboardKey.controlRight,
          );
      final hasShift =
          shortcut.shift ==
          isShiftPressed;

      if (hasTrigger &&
          hasControl &&
          hasShift) {
        if (action ==
                _cutAction ||
            action ==
                _copyAction) {
          if (!isViewMode &&
              !controller.selection.isCollapsed) {
            action();
          }
        } else if (action ==
            _pasteAction) {
          if (!isViewMode) {
            action();
          }
        } else if (action ==
            _newFileAction) {
          newFile();
        } else if (action ==
            _openFileAction) {
          openFile();
        } else if (action ==
            _saveFileAction) {
          saveFile();
        } else if (action ==
            _saveAsFileAction) {
          saveAsFile();
        } else if (action ==
            _quitAction) {
          quit();
        } else if (action ==
            _showAboutAction) {
          showAbout();
        } else if (action ==
            _findAction) {
          if (!isViewMode) {
            showFind();
          }
        } else if (action ==
            _goToLineAction) {
          if (!isViewMode) {
            showGoToLine();
          }
        }
        break;
      }
    }
  }

  static void _newFileAction() {}
  static void _openFileAction() {}
  static void _saveFileAction() {}
  static void _saveAsFileAction() {}
  static void _quitAction() {}
  static void _cutAction() {}
  static void _copyAction() {}
  static void _pasteAction() {}
  static void _findAction() {}
  static void _showAboutAction() {}
  static void _goToLineAction() {}

  static void cut(
    CodeLineEditingController controller,
  ) {
    if (controller.selection.isCollapsed) return;

    final baseIndex = controller.selection.baseIndex;
    final baseOffset = controller.selection.baseOffset;
    final extentIndex = controller.selection.extentIndex;
    final extentOffset = controller.selection.extentOffset;

    int baseCharOffset = 0;
    int extentCharOffset = 0;
    int currentOffset = 0;
    final lines = controller.codeLines;
    for (
      int i = 0;
      i <
          lines.length;
      i++
    ) {
      final lineLength =
          lines[i].text.length +
          1;
      if (i ==
          baseIndex) {
        baseCharOffset =
            (currentOffset +
                    baseOffset)
                .toInt();
      }
      if (i ==
          extentIndex) {
        extentCharOffset =
            (currentOffset +
                    extentOffset)
                .toInt();
        final startOffset =
            baseCharOffset <
                extentCharOffset
            ? baseCharOffset
            : extentCharOffset;
        final endOffset =
            baseCharOffset <
                extentCharOffset
            ? extentCharOffset
            : baseCharOffset;
        final selectedText = controller.text.substring(
          startOffset,
          endOffset,
        );
        Clipboard.setData(
          ClipboardData(
            text: selectedText,
          ),
        );
        controller.text = controller.text.replaceRange(
          startOffset,
          endOffset,
          '',
        );
        controller.selection = CodeLineSelection(
          baseIndex: baseIndex,
          baseOffset: baseOffset,
          extentIndex: baseIndex,
          extentOffset: baseOffset,
        );
        return;
      }
      currentOffset += lineLength;
    }
  }

  static void copy(
    CodeLineEditingController controller,
  ) {
    // Check if selection is collapsed (no text selected)
    if (controller.selection.isCollapsed) return;

    final baseIndex = controller.selection.baseIndex;
    final baseOffset = controller.selection.baseOffset;
    final extentIndex = controller.selection.extentIndex;
    final extentOffset = controller.selection.extentOffset;

    int baseCharOffset = 0;
    int extentCharOffset = 0;
    int currentOffset = 0;
    final lines = controller.codeLines;
    for (
      int i = 0;
      i <
          lines.length;
      i++
    ) {
      final lineLength =
          lines[i].text.length +
          1;
      if (i ==
          baseIndex) {
        baseCharOffset =
            (currentOffset +
                    baseOffset)
                .toInt();
      }
      if (i ==
          extentIndex) {
        extentCharOffset =
            (currentOffset +
                    extentOffset)
                .toInt();
        final startOffset =
            baseCharOffset <
                extentCharOffset
            ? baseCharOffset
            : extentCharOffset;
        final endOffset =
            baseCharOffset <
                extentCharOffset
            ? extentCharOffset
            : baseCharOffset;
        final selectedText = controller.text.substring(
          startOffset,
          endOffset,
        );
        Clipboard.setData(
          ClipboardData(
            text: selectedText,
          ),
        );
        return;
      }
      currentOffset += lineLength;
    }
  }

  static Future<
    void
  >
  paste(
    CodeLineEditingController controller,
  ) async {
    final clipboardData = await Clipboard.getData(
      'text/plain',
    );
    if (clipboardData ==
            null ||
        clipboardData.text ==
            null ||
        clipboardData.text!.isEmpty) {
      return; // Skip if no valid clipboard text
    }

    final selection = controller.selection;

    // Compute start and end offsets for the current selection
    int baseCharOffset = 0;
    int extentCharOffset = 0;
    int currentOffset = 0;
    final lines = controller.codeLines;
    for (
      int i = 0;
      i <
          lines.length;
      i++
    ) {
      final lineLength =
          lines[i].text.length +
          1; // +1 for newline
      if (i ==
          selection.baseIndex) {
        baseCharOffset =
            currentOffset +
            selection.baseOffset;
      }
      if (i ==
          selection.extentIndex) {
        extentCharOffset =
            currentOffset +
            selection.extentOffset;
        break;
      }
      currentOffset += lineLength;
    }

    // Determine the range to replace (handles both forward and backward selections)
    final startOffset =
        baseCharOffset <
            extentCharOffset
        ? baseCharOffset
        : extentCharOffset;
    final endOffset =
        baseCharOffset <
            extentCharOffset
        ? extentCharOffset
        : baseCharOffset;

    // Replace the selected text with clipboard content
    controller.text = controller.text.replaceRange(
      startOffset,
      endOffset,
      clipboardData.text!,
    );

    // Compute new cursor position after pasting
    final newOffset =
        startOffset +
        clipboardData.text!.length;
    int newOffsetSoFar = 0;
    int newLine = 0;
    // Re-fetch codeLines to reflect the updated text
    final updatedLines = controller.codeLines;
    if (updatedLines.isEmpty) {
      // Handle empty document case
      controller.selection = CodeLineSelection(
        baseIndex: 0,
        baseOffset: newOffset,
        extentIndex: 0,
        extentOffset: newOffset,
      );
      return;
    }

    for (
      int i = 0;
      i <
          updatedLines.length;
      i++
    ) {
      final lineLength =
          updatedLines[i].text.length +
          1; // +1 for newline
      if (newOffsetSoFar +
              lineLength >
          newOffset) {
        final newColumn =
            newOffset -
            newOffsetSoFar;
        controller.selection = CodeLineSelection(
          baseIndex: newLine,
          baseOffset: newColumn,
          extentIndex: newLine,
          extentOffset: newColumn,
        );
        break;
      }
      newOffsetSoFar += lineLength;
      newLine++;
    }

    // If newOffset exceeds all lines, place cursor at the end of the last line
    if (newLine >=
        updatedLines.length) {
      final lastLine = updatedLines.isNotEmpty
          ? updatedLines.length -
                1
          : 0;
      final lastLineLength = updatedLines.isNotEmpty
          ? updatedLines[lastLine].text.length
          : 0;
      controller.selection = CodeLineSelection(
        baseIndex: lastLine,
        baseOffset: lastLineLength,
        extentIndex: lastLine,
        extentOffset: lastLineLength,
      );
    }
  }
}

/// Either type for handling success or failure.
typedef Either<
  L,
  R
> = Object;

class Left<
  L,
  R
> {
  final L value;
  const Left(
    this.value,
  );
}

class Right<
  L,
  R
> {
  final R value;
  const Right(
    this.value,
  );
}

extension EitherExtension<
  L,
  R
>
    on
        Either<
          L,
          R
        > {
  void fold(
    void Function(
      L,
    )
    onLeft,
    void Function(
      R,
    )
    onRight,
  ) {
    if (this
        is Left<
          L,
          R
        >) {
      onLeft(
        (this
                as Left<
                  L,
                  R
                >)
            .value,
      );
    } else if (this
        is Right<
          L,
          R
        >) {
      onRight(
        (this
                as Right<
                  L,
                  R
                >)
            .value,
      );
    }
  }
}
