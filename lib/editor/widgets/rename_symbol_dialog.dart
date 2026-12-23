import 'package:flutter/material.dart';
import '../../app/ide_session.dart';
import '../../app/project_rename.dart';
import '../../core/opencode/tools.dart' show renameNameError;

class RenameSymbolDialog extends StatefulWidget {
  const RenameSymbolDialog({super.key,required this.session,required this.root,
    required this.path,required this.line,required this.column,required this.name});
  final IdeSession session;
  final String root,path,name;
  final int line,column;

  @override
  State<RenameSymbolDialog> createState() => _RenameSymbolDialogState();
}

class _RenameSymbolDialogState extends State<RenameSymbolDialog> {
  late final _name = TextEditingController(text:widget.name)
    ..selection = TextSelection(baseOffset:0,extentOffset:widget.name.length);
  RenamePlan? _plan;
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    final error = renameNameError(widget.name,_name.text);
    if (error != null) {
      setState(() => _error = error);
      return;
    }
    final plan = _plan;
    setState(() { _busy = true; _error = null; });
    try {
      if (plan == null) {
        final preview = await RenamePlan.preview(widget.root,widget.path,widget.name,
            widget.line,widget.column,_name.text);
        if (mounted) setState(() => _plan = preview);
      } else {
        await widget.session.applyRename(plan);
        if (mounted) Navigator.pop(context,plan.count);
      }
    } catch (e) {
      if (mounted) setState(() { _error = e.toString(); _plan = null; });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final plan = _plan;
    final theme = Theme.of(context);
    return PopScope(
      canPop:!_busy || plan == null,
      child:AlertDialog(
        title:const Text('Rename Symbol'),
        content:SizedBox(
          width:560,
          child:Column(mainAxisSize:MainAxisSize.min,crossAxisAlignment:CrossAxisAlignment.start,children:[
            TextField(
              controller:_name,autofocus:true,enabled:!_busy,
              autocorrect:false,enableSuggestions:false,
              decoration:InputDecoration(labelText:'Rename ${widget.name} to'),
              onChanged:(_) => setState(() { _plan = null; _error = null; }),
              onSubmitted:(_) { if (_plan == null) _submit(); },
            ),
            if (_busy) const LinearProgressIndicator(),
            if (_error != null) Flexible(child:SingleChildScrollView(
              child:Text(_error!,style:TextStyle(color:theme.colorScheme.error)))),
            if (plan != null) ...[
              const SizedBox(height:12),
              Text('${plan.count} replacements in ${plan.files.length} files',
                  style:theme.textTheme.titleSmall),
              if (plan.skipped.isNotEmpty)
                Text('${plan.skipped.length} unresolved or skipped. Review before applying.',
                    style:TextStyle(color:theme.colorScheme.error)),
              Flexible(child:SizedBox(width:560,height:350,child:ListView.builder(
                itemCount:plan.files.length+(plan.skipped.isEmpty ? 0 : 1),
                itemBuilder:(context,index) {
                  if (index == plan.files.length) {
                    return ExpansionTile(title:const Text('Excluded from rename'),children:[
                      for (final item in plan.skipped.take(100)) Text(item),
                      if (plan.skipped.length > 100) const Text('Showing first 100'),
                    ]);
                  }
                  final file = plan.files[index];
                  return ExpansionTile(
                    key:PageStorageKey(file.path),initiallyExpanded:index == 0,
                    title:Text(file.path),subtitle:Text('${file.count} replacements'),
                    children:[
                      for (final line in file.lines)
                        Container(
                          width:double.infinity,padding:const EdgeInsets.symmetric(vertical:5),
                          child:SelectableText.rich(TextSpan(
                            style:TextStyle(fontFamily:'monospace',fontSize:12,
                                color:theme.colorScheme.onSurface),
                            children:[
                              TextSpan(text:'${line.number}  − ${line.before}\n',
                                  style:TextStyle(color:theme.colorScheme.error)),
                              TextSpan(text:'${line.number}  + ${line.after}',
                                  style:TextStyle(color:theme.colorScheme.primary)),
                            ],
                          )),
                        ),
                    ],
                  );
                },
              ))),
            ],
          ]),
        ),
        actions:[
          TextButton(onPressed:_busy && plan != null ? null : () => Navigator.pop(context),
              child:const Text('Cancel')),
          FilledButton(onPressed:_busy ? null : _submit,
              child:Text(plan == null ? 'Preview' : 'Apply rename')),
        ],
      ),
    );
  }
}
