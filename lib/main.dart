import 'dart:async';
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
import 'package:url_launcher/url_launcher.dart';

void main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  await windowManager.ensureInitialized();
  runApp(MarkdownEditorApp(initialArgs: args));
}

/// The main application widget for MarkLite.
class MarkdownEditorApp extends StatelessWidget {
  final List<String> initialArgs;
  const MarkdownEditorApp({super.key, this.initialArgs = const []});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'MarkLite',
      theme: ThemeData(
        primarySwatch: Colors.grey,
        primaryColor: Colors.black,
        useMaterial3: true,
      ),
      home: MarkdownEditorScreen(initialArgs: initialArgs),
    );
  }
}

/// The main screen for editing and viewing Markdown files.
class MarkdownEditorScreen extends StatefulWidget {
  final List<String> initialArgs;
  const MarkdownEditorScreen({super.key, this.initialArgs = const []});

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
  final FocusNode _findFocusNode = FocusNode(); // FIX 56: Focus node for find panel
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

  // Estimated line height for smooth scrolling to a line (keep in sync with editor font size)
  final double _estimatedLineHeight = 20.0;

  @override
  void initState() {
    super.initState();

    windowManager.addListener(this);
    windowManager.setPreventClose(true); // intercept window X (close)

    _lifecycle = AppLifecycleListener(
      onExitRequested: () async {
        // Treat OS-initiated exit like clicking X: Save -> stay open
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

    // FIX 21: Request focus on init to ensure shortcuts work without clicking
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _keyboardFocusNode.requestFocus();
      //print('Initial focus requested for _keyboardFocusNode');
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
    _findFocusNode.dispose(); // FIX 56: Dispose find focus node
    _cursorPosition.dispose();
    _isInsertMode.dispose();
    _isCapsLockOn.dispose();
    _documentStats.dispose();
    windowManager.removeListener(this);
    RawKeyboard.instance.removeListener(_handleKeyEvent);
    super.dispose();
  }

  // FIX 22: Handle window focus changes to restore focus to _keyboardFocusNode
  @override
  void onWindowFocus() {
    _keyboardFocusNode.requestFocus();
    //print('Window gained focus, requested focus for _keyboardFocusNode');
  }

  @override
  void onWindowClose() async {
    if (_isProgrammaticQuit) {
      // Quit command: Save -> close; Discard -> close; Cancel -> stay
      final ok = await _checkUnsavedChanges('quitting', proceedOnSave: false);
      if (ok) {
        await windowManager.setPreventClose(false);
        await windowManager.close(); // will actually close now
        return;
      } else {
        _isProgrammaticQuit = false; // reset since we're not quitting anymore
        return; // stay open
      }
    } else {
      // Window X: Save -> stay; Discard -> close; Cancel -> stay
      final ok = await _checkUnsavedChanges('quitting', proceedOnSave: false);
      if (ok) {
        await windowManager.setPreventClose(false);
        await windowManager.close();
        return;
      } else {
        return; // stay open
      }
    }
  }

  int _positionToOffset(CodeLinePosition position) {
    int offset = 0;
    final lines = _controller.codeLines;
    for (int i = 0; i < position.index && i < lines.length; i++) {
      offset += lines[i].text.length + 1; // +1 for newline
    }
    offset += position.offset.toInt();
    return offset;
  }

  CodeLinePosition _offsetToPosition(int charOffset) {
    final lines = _controller.codeLines;
    int currentOffset = 0;
    for (int i = 0; i < lines.length; i++) {
      final lineLength = lines[i].text.length + 1; // +1 for newline
      if (currentOffset + lineLength > charOffset) {
        return CodeLinePosition(
          index: i,
          offset: charOffset - currentOffset,
        );
      }
      currentOffset += lineLength;
    }
    // If offset is beyond the text, return the last position
    return CodeLinePosition(
      index: lines.length - 1,
      offset: lines.last.text.length,
    );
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
    _debounceTimer = Timer(
      const Duration(milliseconds: 300),
      () {
        setState(() {
          _markdownText = _controller.text;
        });
      },
    );
  }

  void _updateCursorPosition() {
    final text = _controller.text;
    final selection = _controller.selection;

    // Check if text is empty or selection indices are invalid
    if (text.isEmpty || selection.baseIndex < 0 || selection.baseOffset < 0) {
      _cursorPosition.value = const CursorPosition(1, 1);
      return;
    }

    final position = CodeLinePosition(
      index: selection.baseIndex,
      offset: selection.baseOffset,
    );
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
    final wordCount = text.trim().isEmpty
        ? 0
        : text.trim().split(RegExp(r'\s+')).length;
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
    // FIX 51: Request focus based on mode, post-frame to avoid rebuild conflicts
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_isViewMode) {
        _keyboardFocusNode.requestFocus();
        //print('Toggled to view mode, focus requested for _keyboardFocusNode');
      } else {
        _textFieldFocusNode.requestFocus();
        //print('Toggled to edit mode, focus requested for _textFieldFocusNode');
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

    // Check for invalid selection
    if (text.isEmpty || selection.baseIndex < 0 || selection.baseOffset < 0) {
      return;
    }

    final position = CodeLinePosition(
      index: selection.baseIndex,
      offset: selection.baseOffset,
    );
    final offset = _positionToOffset(position);
    if (offset < 0 || offset >= text.length) {
      return;
    }

    _onControllerChanged();

    // Adjust the selection to prevent the cursor from moving forward in overwrite mode
    final newPosition = _offsetToPosition(offset);
    _controller.selection = CodeLineSelection(
      baseIndex: newPosition.index,
      baseOffset: newPosition.offset,
      extentIndex: newPosition.index,
      extentOffset: newPosition.offset,
    );
  }

  /// Checks for unsaved changes and prompts the user if necessary.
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
      focusNode: _keyboardFocusNode, // FIX 52: Use _keyboardFocusNode for global dialogs
    );

    // If the user chose "Save", we've already saved inside the dialog service.
    // Return whether the caller wants to proceed (close) after saving.
    if (result == UnsavedChangesAction.save) {
      return proceedOnSave; // true -> close, false -> stay open
    }

    if (result == UnsavedChangesAction.discard) {
      return true; // proceed with close
    }

    // Cancel (or dialog dismissed)
    return false;
  }

  /// Moves the cursor to the specified line number.
  /// Smoothly scroll the editor so that the given line index is visible.
  void _scrollToLineIndex(int lineIndex) {
    try {
      _scrollController.verticalScroller.animateTo(
        lineIndex * _estimatedLineHeight,
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeInOut,
      );
    } catch (_) {
      // If the scroll controller isn't attached yet, ignore.
    }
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
    return RawKeyboardListener(
      // FIX 53: Use _keyboardFocusNode for listener
      focusNode: _keyboardFocusNode,
      autofocus: true,
      onKey: (RawKeyEvent event) {
        if (event is RawKeyDownEvent) {
          // Treat numeric keypad Enter as a regular newline in edit mode
          if (!_isViewMode && event.logicalKey == LogicalKeyboardKey.numpadEnter) {
            final sel = _controller.selection;
            final base = _positionToOffset(CodeLinePosition(index: sel.baseIndex, offset: sel.baseOffset));
            final extent = _positionToOffset(CodeLinePosition(index: sel.extentIndex, offset: sel.extentOffset));
            final startOffset = base < extent ? base : extent;
            final endOffset = base < extent ? extent : base;

            // Replace selection with a newline
            final newText = _controller.text.replaceRange(startOffset, endOffset, '\n');
            _controller.text = newText;

            // Move caret to just after the newline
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
          // FIX 1: Added debug logging for key events
          //print('Key: ${event.logicalKey.keyLabel}, Down: ${event is RawKeyDownEvent}, Physical: ${event.physicalKey.debugName}, Modifiers: ${HardwareKeyboard.instance.logicalKeysPressed}');
          // FIX 2: Pass context and _keyboardFocusNode to handleShortcut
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
            () {}, // Placeholder for findNext
            () {}, // Placeholder for findPrevious
            context,
            _keyboardFocusNode,
          );
          // FIX 3: Increased debounce to 200ms and reset focus after shortcut
          Future.delayed(const Duration(milliseconds: 200), () {
            _isProcessingShortcut = false;
            FocusManager.instance.primaryFocus?.unfocus();
            if (_isViewMode) {
              _keyboardFocusNode.requestFocus();
              //print('Shortcut processed in view mode, focus restored to _keyboardFocusNode');
            } else if (_showFindPanel) {
              // FIX 56: Restore focus to find panel if open
              // FIX 57: Preserve current focus (find or replace) instead of forcing findFocusNode
              FocusManager.instance.primaryFocus?.requestFocus();
              //print('Shortcut processed with find panel open, focus preserved');
            } else {
              _textFieldFocusNode.requestFocus();
              //print('Shortcut processed in edit mode, focus restored to _textFieldFocusNode');
            }
          });
        }
      },
      child: Scaffold(
        body: Column(
          children: [
            Container(
              color: Colors.grey[200],
              padding: const EdgeInsets.symmetric(horizontal: 8.0, vertical: 4.0),
              child: ToolbarWidget(
                isViewMode: _isViewMode,
                hasSelection: !_isViewMode && !_controller.selection.isCollapsed,
                onNew: _newFile,
                onOpen: _openFile,
                onSave: _saveFile,
                onSaveAs: _saveAsFile,
                onQuit: _quitApp,
                onCut: () {}, // Disable toolbar cut, rely on re_editor
                onCopy: () {}, // Disable toolbar copy, rely on re_editor
                onPaste: () {}, // Disable toolbar paste, rely on re_editor
                onFind: _showFindDialog,
                onGoToLine: _showGoToLineDialog,
                onAbout: _showAboutDialog,
                onToggleMode: _toggleMode,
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
                  // FIX 56: Restore focus to editor when closing find panel
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    _textFieldFocusNode.requestFocus();
                    //print('Find panel closed, focus restored to _textFieldFocusNode');
                  });
                },
                findFocusNode: _findFocusNode, // FIX 56: Pass find focus node
                replaceFocusNode: FocusNode(), // FIX 57: Pass replace focus node
                editorFocusNode: _textFieldFocusNode, // FIX 56: Pass editor focus node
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
                              children: const [
                                SizedBox(width: 12),
                                SizedBox(width: 12, height: 12, child: CircularProgressIndicator(strokeWidth: 2)),
                                SizedBox(width: 6),
                                Text('Saving...', style: TextStyle(fontSize: 12, color: Colors.black)),
                              ],
                            );
                          }
                          if (msg != null) {
                            return Row(
                              children: [
                                const SizedBox(width: 12),
                                Text(msg, style: const TextStyle(fontSize: 12, color: Colors.black)),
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

  /// Builds the Markdown editor widget using CodeEditor.
  Widget _buildEditor() => Padding(
        padding: const EdgeInsets.all(8.0),
        child: Container(
          padding: const EdgeInsets.all(8.0),
          decoration: BoxDecoration(
            border: Border.all(color: Colors.grey),
            borderRadius: BorderRadius.circular(4.0),
          ),
          child: CodeEditor(
            focusNode: _textFieldFocusNode,
            controller: _controller,
            scrollController: _scrollController,
            style: CodeEditorStyle(
              fontSize: 16,
              textColor: Colors.black,
              cursorColor: Colors.black,
              selectionColor: Colors.yellow.withOpacity(0.5),
              codeTheme: CodeHighlightTheme(
                languages: {
                  'markdown': CodeHighlightThemeMode(mode: langMarkdown),
                },
                theme: atomOneLightTheme,
              ),
            ),
            indicatorBuilder: (context, editingController, chunkController, notifier) {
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
            onChanged: (_) {
              _onTextFieldChanged();
            },
          ),
        ),
      );

  /// Builds the Markdown preview widget.
  Widget _buildPreview() => Padding(
        padding: const EdgeInsets.all(8.0),
        child: Markdown(
          data: _markdownText,
          padding: const EdgeInsets.all(8.0),
          styleSheet: MarkdownStyleSheet(
            p: const TextStyle(fontSize: 16),
            h1: const TextStyle(fontSize: 32, fontWeight: FontWeight.bold),
            h2: const TextStyle(fontSize: 24, fontWeight: FontWeight.bold),
            h3: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
            code: const TextStyle(fontFamily: 'monospace', backgroundColor: Colors.black12),
          ),
        ),
      );

  void _newFile() async {
    if (await _checkUnsavedChanges('creating a new file')) {
      _dialogService.showConfirmation(
        context,
        title: 'New File',
        message: 'This will clear the current Markdown content. Proceed?',
        onConfirm: () {
          _updateState('', null, newFile: true);
          Navigator.of(context).pop();
          // FIX 36: Explicit focus restoration after dialog
          WidgetsBinding.instance.addPostFrameCallback((_) {
            _textFieldFocusNode.requestFocus();
            //print('New file confirmed, focus restored to _textFieldFocusNode');
          });
        },
        focusNode: _keyboardFocusNode, // FIX 54: Use _keyboardFocusNode for dialog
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
              // FIX 48: Only update state if a file was selected
              if (data.file != null) {
                _updateState(data.content, data.file, newFile: false);
              } else {
                //print('File open cancelled, no state update');
              }
              // FIX 5: Reset focus after file picker
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (_isViewMode) {
                  _keyboardFocusNode.requestFocus();
                  //print('File open cancelled or opened in view mode, focus restored to _keyboardFocusNode');
                } else {
                  _textFieldFocusNode.requestFocus();
                  //print('File opened in edit mode, focus restored to _textFieldFocusNode');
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
              // FIX 6: Reset focus after save
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (_isViewMode) {
                  _keyboardFocusNode.requestFocus();
                  //print('File saved in view mode, focus restored to _keyboardFocusNode');
                } else {
                  _textFieldFocusNode.requestFocus();
                  //print('File saved in edit mode, focus restored to _textFieldFocusNode');
                }
              });
            } else {
              // No current file; delegate to Save As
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
              // FIX 7: Reset focus after save as
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (_isViewMode) {
                  _keyboardFocusNode.requestFocus();
                  //print('File saved as in view mode, focus restored to _keyboardFocusNode');
                } else {
                  _textFieldFocusNode.requestFocus();
                  //print('File saved as in edit mode, focus restored to _textFieldFocusNode');
                }
              });
            } else {
              // User cancelled Save As
              _isSaving.value = false;
              _setSaveMessage(null);
              // FIX 8: Reset focus after cancel
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (_isViewMode) {
                  _keyboardFocusNode.requestFocus();
                  //print('Save As cancelled in view mode, focus restored to _keyboardFocusNode');
                } else {
                  _textFieldFocusNode.requestFocus();
                  //print('Save As cancelled in edit mode, focus restored to _textFieldFocusNode');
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
    await windowManager.close(); // will route through onWindowClose()
  }

  void _showAboutDialog() {
    _dialogService.showAbout(context, _keyboardFocusNode);
    // FIX 9: Reset focus after about dialog
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_isViewMode) {
        _keyboardFocusNode.requestFocus();
        //print('About dialog opened in view mode, focus will be restored to _keyboardFocusNode');
      } else {
        _textFieldFocusNode.requestFocus();
        //print('About dialog opened in edit mode, focus will be restored to _textFieldFocusNode');
      }
    });
  }

  void _showFindDialog() {
    if (!_isViewMode) {
      setState(() {
        _showFindPanel = true;
      });
      // FIX 56: Set focus to find panel's search field
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _findFocusNode.requestFocus();
        //print('Find panel opened, focus set to _findFocusNode');
      });
    }
  }

  void _showGoToLineDialog() {
    if (!_isViewMode) {
      _dialogService.showGoToLineDialog(context, _goToLine, _textFieldFocusNode);
      // FIX 11: Reset focus after showing go to line dialog
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _textFieldFocusNode.requestFocus();
        //print('Go to line dialog opened, focus will be restored to _textFieldFocusNode');
      });
    }
  }
}

/// Data class to hold cursor position (row, column).
class CursorPosition {
  final int row;
  final int column;

  const CursorPosition(this.row, this.column);
}

/// Data class to hold document stats (word and character count).
class DocumentStats {
  final int wordCount;
  final int charCount;

  const DocumentStats(this.wordCount, this.charCount);
}

/// Widget for displaying the status bar with Insert, Caps Lock, stats, and cursor position.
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
    return Container(
      width: double.infinity,
      height: 24,
      color: Colors.grey[200],
      padding: const EdgeInsets.symmetric(horizontal: 8.0),
      child: Row(
        children: [
          ValueListenableBuilder<bool>(
            valueListenable: isInsertMode,
            builder: (context, insertMode, child) {
              return Text(
                'INS: ${insertMode ? 'On' : 'Off'}',
                style: const TextStyle(fontSize: 12, color: Colors.black),
              );
            },
          ),
          const SizedBox(width: 16),
          ValueListenableBuilder<bool>(
            valueListenable: isCapsLockOn,
            builder: (context, capsLockOn, child) {
              return Text(
                'CAP: ${capsLockOn ? 'On' : 'Off'}',
                style: const TextStyle(fontSize: 12, color: Colors.black),
              );
            },
          ),
          const SizedBox(width: 16),
          ValueListenableBuilder<DocumentStats>(
            valueListenable: documentStats,
            builder: (context, stats, child) {
              return Text(
                'Words: ${stats.wordCount}, Chars: ${stats.charCount}',
                style: const TextStyle(fontSize: 12, color: Colors.black),
              );
            },
          ),
          const Spacer(),
          ValueListenableBuilder<CursorPosition>(
            valueListenable: cursorPosition,
            builder: (context, position, child) {
              return Text(
                'Row: ${position.row}, Col: ${position.column}',
                style: const TextStyle(fontSize: 12, color: Colors.black),
              );
            },
          ),
        ],
      ),
    );
  }
}

/// Widget for the toolbar with action buttons.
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
  Widget build(BuildContext context) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.start,
      children: [
        IconButton(
          icon: const Icon(Icons.add),
          color: Colors.black,
          tooltip: 'New (Ctrl+N)',
          onPressed: onNew,
        ),
        IconButton(
          icon: const Icon(Icons.folder_open),
          color: Colors.black,
          tooltip: 'Open (Ctrl+O)',
          onPressed: onOpen,
        ),
        IconButton(
          icon: const Icon(Icons.save),
          color: Colors.black,
          tooltip: 'Save (Ctrl+S)',
          onPressed: onSave,
        ),
        IconButton(
          icon: const Icon(Icons.save_as),
          color: Colors.black,
          tooltip: 'Save As (Ctrl+Shift+S)',
          onPressed: onSaveAs,
        ),
        IconButton(
          icon: const Icon(Icons.exit_to_app),
          color: Colors.black,
          tooltip: 'Quit (Ctrl+Q)',
          onPressed: onQuit,
        ),
        const SizedBox(width: 8.0),
        IconButton(
          icon: const Icon(Icons.content_cut),
          color: Colors.black,
          tooltip: 'Cut (Ctrl+X)',
          onPressed: isViewMode ? null : (hasSelection ? onCut : null),
        ),
        IconButton(
          icon: const Icon(Icons.content_copy),
          color: Colors.black,
          tooltip: 'Copy (Ctrl+C)',
          onPressed: isViewMode ? null : (hasSelection ? onCopy : null),
        ),
        IconButton(
          icon: const Icon(Icons.content_paste),
          color: Colors.black,
          tooltip: 'Paste (Ctrl+V)',
          onPressed: isViewMode ? null : onPaste,
        ),
        IconButton(
          icon: const Icon(Icons.search),
          color: Colors.black,
          tooltip: 'Find/Replace (Ctrl+F)',
          onPressed: isViewMode ? null : onFind,
        ),
        IconButton(
          icon: const Icon(Icons.format_line_spacing),
          color: Colors.black,
          tooltip: 'Go to Line (Ctrl+G)',
          onPressed: isViewMode ? null : onGoToLine,
        ),
        const SizedBox(width: 8.0),
        IconButton(
          icon: const Icon(Icons.help),
          color: Colors.black,
          tooltip: 'About (F1)',
          onPressed: onAbout,
        ),
        const Spacer(),
        TextButton.icon(
          icon: Icon(
            isViewMode ? Icons.edit : Icons.visibility,
            size: 24,
            color: Colors.black,
          ),
          label: Text(
            isViewMode ? 'Edit' : 'View',
            style: const TextStyle(fontSize: 14, color: Colors.black),
          ),
          style: TextButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 12.0, vertical: 8.0),
            side: BorderSide(color: Colors.black),
            iconColor: Colors.black,
            textStyle: const TextStyle(color: Colors.black),
          ),
          onPressed: onToggleMode,
        ),
      ],
    );
  }
}

/// Custom widget for the find and replace panel.
class CodeFindPanelView extends StatefulWidget {
  final CodeLineEditingController controller;
  final CodeFindController findController;
  final bool readOnly;
  final VoidCallback onClose;
  final FocusNode findFocusNode; // FIX 56: Focus node for find panel
  final FocusNode replaceFocusNode; // FIX 57: Focus node for replace panel
  final FocusNode editorFocusNode; // FIX 56: Focus node for editor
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
  final double _lineHeight = 20.0; // Estimated line height (fontSize + spacing)

  @override
  void initState() {
    super.initState();
    // Trigger search on button, not on change
    // FIX 56: Request focus for find panel's search field
    WidgetsBinding.instance.addPostFrameCallback((_) {
      widget.findFocusNode.requestFocus();
      //print('CodeFindPanelView initialized, focus set to findFocusNode');
    });
  }

  @override
  void dispose() {
    _findController.dispose();
    _replaceController.dispose();
    widget.replaceFocusNode.dispose(); // FIX 57: Dispose replace focus node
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
        final lineLength = widget.controller.codeLines[i].text.length + 1; // +1 for newline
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
    // FIX 57: Preserve current focus (find or replace) after search
    FocusManager.instance.primaryFocus?.requestFocus();
  }

  void _nextMatch() {
    if (_matches.isEmpty) return;
    setState(() {
      _currentMatchIndex = (_currentMatchIndex + 1) % _matches.length;
      widget.controller.selection = _matches[_currentMatchIndex];
      _scrollToSelection();
    });
    // FIX 57: Preserve current focus (find or replace)
    FocusManager.instance.primaryFocus?.requestFocus();
  }

  void _previousMatch() {
    if (_matches.isEmpty) return;
    setState(() {
      _currentMatchIndex = (_currentMatchIndex - 1) < 0 ? _matches.length - 1 : _currentMatchIndex - 1;
      widget.controller.selection = _matches[_currentMatchIndex];
      _scrollToSelection();
    });
    // FIX 57: Preserve current focus (find or replace)
    FocusManager.instance.primaryFocus?.requestFocus();
  }

  void _replace() {
    if (_currentMatchIndex < 0) return;
    final match = _matches[_currentMatchIndex];
    final startOffset = _positionToOffset(match.base);
    final endOffset = _positionToOffset(match.extent);
    final newText = widget.controller.text.replaceRange(startOffset, endOffset, _replaceController.text);
    widget.controller.text = newText;
    _search(); // Recompute matches after replacement
    // FIX 57: Preserve current focus (find or replace)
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
    _search(); // Recompute matches after replacement
    // FIX 57: Preserve current focus (find or replace)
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
      offset += lines[i].text.length + 1; // +1 for newline
    }
    offset += position.offset.toInt();
    return offset;
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(8.0),
      color: Colors.grey[200],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _findController,
                  focusNode: widget.findFocusNode, // FIX 56: Use find focus node
                  decoration: const InputDecoration(labelText: 'Find'),
                  onSubmitted: (value) => _search(),
                ),
              ),
              const SizedBox(width: 8.0),
              Expanded(
                child: TextField(
                  controller: _replaceController,
                  focusNode: widget.replaceFocusNode, // FIX 57: Use replace focus node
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
                _matches.isEmpty
                    ? 'No matches found'
                    : 'Match ${_currentMatchIndex + 1} of ${_matches.length}',
                style: const TextStyle(fontSize: 12),
              ),
              const SizedBox(width: 8.0),
              ElevatedButton(
                onPressed: _search,
                child: const Text('Find'),
              ),
              const SizedBox(width: 8.0),
              ElevatedButton(
                onPressed: _matches.isNotEmpty ? _nextMatch : null,
                child: const Text('Next'),
              ),
              const SizedBox(width: 8.0),
              ElevatedButton(
                onPressed: _matches.isNotEmpty ? _previousMatch : null,
                child: const Text('Previous'),
              ),
              const SizedBox(width: 8.0),
              if (!widget.readOnly)
                ElevatedButton(
                  onPressed: _currentMatchIndex >= 0 ? _replace : null,
                  child: const Text('Replace'),
                ),
              if (!widget.readOnly) const SizedBox(width: 8.0),
              if (!widget.readOnly)
                ElevatedButton(
                  onPressed: _matches.isNotEmpty ? _replaceAll : null,
                  child: const Text('Replace All'),
                ),
              const SizedBox(width: 8.0),
              ElevatedButton(
                onPressed: widget.onClose,
                child: const Text('Close'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Service for handling file operations.
class FileService {
  File? _currentFile;

  File? get currentFile => _currentFile;
  void setCurrentFile(File? file) => _currentFile = file;

  /// Open a Markdown file via native dialog
  Future<Either<String, FileData>> openFile() async {
    try {
      const md = fs.XTypeGroup(label: 'Markdown', extensions: <String>['md']);
      final fs.XFile? picked = await fs.openFile(
        acceptedTypeGroups: <fs.XTypeGroup>[md],
      );
      if (picked == null) {
        return const Right(FileData('', null)); // user canceled
      }
      final file = File(picked.path);
      final content = await file.readAsString();
      _currentFile = file;
      return Right(FileData(content, file));
    } catch (e) {
      return Left('Failed to open file: $e');
    }
  }

  /// Save to the current file (no dialog)
  Future<Either<String, File?>> saveFile(String content) async {
    if (_currentFile == null) return const Right(null);
    try {
      await _currentFile!.writeAsString(content);
      return Right(_currentFile);
    } catch (e) {
      return Left('Failed to save file: $e');
    }
  }

  /// Save As… (native dialog)
  Future<Either<String, File?>> saveAsFile(String content) async {
    try {
      final fs.FileSaveLocation? loc = await fs.getSaveLocation(
        suggestedName: (_currentFile?.uri.pathSegments.isNotEmpty ?? false)
            ? _currentFile!.uri.pathSegments.last
            : 'document.md',
      );
      if (loc == null) return const Right(null); // user canceled
      final file = File(loc.path);
      await file.writeAsString(content);
      _currentFile = file;
      return Right(file);
    } catch (e) {
      return Left('Failed to save file: $e');
    }
  }

  /// Load file by a known path (e.g., CLI arg)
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

/// Data class for file content and associated file.
class FileData {
  final String content;
  final File? file;

  const FileData(this.content, this.file);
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
    foregroundColor: WidgetStateProperty.all(Colors.black),
    side: WidgetStateProperty.all(const BorderSide(color: Colors.black)),
  );

  void showError(BuildContext context, String message, FocusNode focusNode) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Error'),
        content: Text(message),
        actions: [
          TextButton(
            style: _blackButtonStyle,
            onPressed: () {
              Navigator.of(context).pop();
              // FIX 38: Explicit focus restoration after error dialog
              WidgetsBinding.instance.addPostFrameCallback((_) {
                focusNode.requestFocus();
                //print('Error dialog closed, focus restored to focusNode');
              });
            },
            child: const Text('OK'),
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
    required FocusNode focusNode,
  }) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            style: _blackButtonStyle,
            onPressed: () {
              onConfirm();
            },
            child: const Text('OK'),
          ),
          TextButton(
            style: _blackButtonStyle,
            onPressed: () {
              Navigator.of(context).pop();
              // FIX 40: Explicit focus restoration after canceling confirmation
              WidgetsBinding.instance.addPostFrameCallback((_) {
                focusNode.requestFocus();
                //print('Confirmation dialog cancelled, focus restored to focusNode');
              });
            },
            child: const Text('Cancel'),
          ),
        ],
      ),
    );
  }

  void showAbout(BuildContext context, FocusNode focusNode) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('About MarkLite'),
        content: SizedBox(
          width: 300,
          height: 140,
          child: Markdown(
            data: '''
**MarkLite**  
Lightweight Markdown Viewer/Editor  
Version: 0.1.4  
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
            style: _blackButtonStyle,
            onPressed: () {
              Navigator.of(context).pop();
              // FIX 41: Explicit focus restoration after about dialog
              WidgetsBinding.instance.addPostFrameCallback((_) {
                focusNode.requestFocus();
                //print('About dialog closed, focus restored to focusNode');
              });
            },
            child: const Text('OK'),
          ),
        ],
      ),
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
      builder: (context) => AlertDialog(
        title: const Text('Unsaved Changes'),
        content: Text('You have unsaved changes. Save before $action?'),
        actions: [
          TextButton(
            style: _blackButtonStyle,
            onPressed: () {
              Navigator.of(context).pop(UnsavedChangesAction.save);
            },
            child: const Text('Save'),
          ),
          TextButton(
            style: _blackButtonStyle,
            onPressed: () {
              Navigator.of(context).pop(UnsavedChangesAction.discard);
            },
            child: const Text('Discard'),
          ),
          TextButton(
            style: _blackButtonStyle,
            onPressed: () {
              Navigator.of(context).pop(UnsavedChangesAction.cancel);
              // FIX 43: Explicit focus restoration after canceling unsaved changes
              WidgetsBinding.instance.addPostFrameCallback((_) {
                focusNode.requestFocus();
                //print('Unsaved changes dialog cancelled, focus restored to focusNode');
              });
            },
            child: const Text('Cancel'),
          ),
        ],
      ),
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
        blackButtonStyle: _blackButtonStyle,
        focusNode: focusNode,
      ),
    );
  }
}

/// Dialog for entering a line number to go to.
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
      // FIX 46: Explicit focus restoration after go to line
      WidgetsBinding.instance.addPostFrameCallback((_) {
        widget.focusNode.requestFocus();
        //print('Go to line dialog confirmed, focus restored to focusNode');
      });
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Please enter a valid line number.')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Go to Line'),
      content: SizedBox(
        width: 300,
        child: Theme(
          data: Theme.of(context).copyWith(
            textSelectionTheme: const TextSelectionThemeData(
              cursorColor: Colors.black,
              selectionColor: Colors.grey,
              selectionHandleColor: Colors.black,
            ),
          ),
          child: TextField(
            controller: _lineController,
            keyboardType: TextInputType.number,
            style: const TextStyle(color: Colors.black),
            cursorColor: Colors.black,
            decoration: const InputDecoration(
              hintText: 'Enter line number',
              border: OutlineInputBorder(borderSide: BorderSide(color: Colors.black)),
              focusedBorder: OutlineInputBorder(borderSide: BorderSide(color: Colors.black)),
              enabledBorder: OutlineInputBorder(borderSide: BorderSide(color: Colors.black)),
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
            // FIX 47: Explicit focus restoration after canceling go to line
            WidgetsBinding.instance.addPostFrameCallback((_) {
              widget.focusNode.requestFocus();
              //print('Go to line dialog cancelled, focus restored to focusNode');
            });
          },
          child: const Text('Cancel'),
        ),
      ],
    );
  }
}

/// Utility class for handling keyboard shortcuts.
class _Shortcuts {
  // FIX 31: Simplified _shortcutActions to use a single callback pattern
  // FIX 55: Removed Ctrl+X, Ctrl+C, Ctrl+V to avoid double-paste, let re_editor handle them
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
    // FIX 19: Skip if only modifiers are pressed
    if (eventKey == LogicalKeyboardKey.controlLeft ||
        eventKey == LogicalKeyboardKey.controlRight ||
        eventKey == LogicalKeyboardKey.shiftLeft ||
        eventKey == LogicalKeyboardKey.shiftRight) {
      return;
    }

    final allKeys = {...keys, eventKey};
    final isShiftPressed =
        allKeys.contains(LogicalKeyboardKey.shiftLeft) || allKeys.contains(LogicalKeyboardKey.shiftRight);

    for (var entry in _shortcutActions.entries) {
      final shortcut = entry.key;
      // FIX 32: Assign actions based on shortcut trigger
      // FIX 55: Skip Ctrl+X, Ctrl+C, Ctrl+V to let re_editor handle natively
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
        // FIX 33: Allow non-editor shortcuts in view mode
        if (shortcut.trigger == LogicalKeyboardKey.keyF ||
            shortcut.trigger == LogicalKeyboardKey.keyG ||
            shortcut.trigger == LogicalKeyboardKey.f3) {
          if (!isViewMode) {
            action();
          }
        } else {
          action();
        }
        // FIX 34: Move focus reset here to apply to all shortcuts
        FocusManager.instance.primaryFocus?.unfocus();
        focusNode.requestFocus();
        //print('Shortcut executed, focus restored to focusNode');
        break;
      }
    }
  }
}

/// Either type for handling success or failure.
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