part of 'tools.dart';

String _bare(String key) => key.split('::').last;

extension _LinkProject on _ProjectIndex {
  void _link() {
    lsp.needsLink = false;
    edges.clear();
    navigation = null;
    callTargets.clear();
    incoming.clear();
    outgoing.clear();
    ambiguous.clear();
    unresolved = semantic.unresolved;
    final libs = _Libraries(units, package, packageAliases);
    final classes = <String,_Unit>{};
    final functions = <String>{};
    final returns = <String,String>{};
    for (final u in units.values) {
      for (final name in u.classes) {
        final key = libs.key(u.path,name);
        if ((libs.definitions[name]?.length ?? 0) > 1) ambiguous.add(name);
        classes[key] = u;
      }
      for (final name in u.functions) {
        if (!name.contains('.') && (libs.definitions[name]?.length ?? 0) > 1) {
          ambiguous.add(name);
        }
        final key = libs.key(u.path,name);
        functions.add(key);
        final type = u.returns[name];
        if (type != null) {
          final resolved = libs.resolve(u.path,type);
          if (resolved != null) returns[key] = resolved;
        }
      }
    }

    String? parentOf(String type) {
      final unit = classes[type];
      if (unit == null) return null;
      final base = unit.parents[_bare(type)];
      return base == null ? null : libs.resolve(unit.path,base);
    }

    String? methodOf(String? type, String method) {
      final visited = <String>{};
      while (type != null && visited.add(type)) {
        if (functions.contains('$type.$method')) return '$type.$method';
        type = parentOf(type);
      }
      return null;
    }

    for (final unit in units.values) {
      final analysis = semantic.resolved[unit.path];
      if (analysis != null) {
        callTargets.addAll(analysis.targets);
        for (final edge in analysis.edges) {
          _add(edge);
        }
        continue;
      }
      String key(String name) => libs.key(unit.path,name);
      String? visible(String name) => libs.resolve(unit.path,name);
      for (final relation in unit.relations) {
        final target = visible(relation.to);
        if (target == null || !classes.containsKey(target)) continue;
        _add((from: key(relation.from), to: target, kind: relation.kind,
            location: relation.location));
        if (relation.kind != 'extends' && relation.kind != 'implements') continue;
        final methods = unit.methods[relation.from];
        if (methods == null) continue;
        for (final entry in methods.entries) {
          final base = methodOf(target, entry.key);
          if (base == null) continue;
          _add((from: '${key(relation.from)}.${entry.key}', to: base,
              kind: relation.kind == 'extends' ? 'overrides' : 'implements',
              location: '${unit.path}:${entry.value}'));
        }
      }
      final targets = lsp.results[unit.path]?.targets;
      for (final call in unit.calls) {
        final position = (call.location,call.column);
        if (targets != null && targets.containsKey(position)) {
          final destination = targets[position];
          if (destination == null) {
            unresolved++;
          } else {
            callTargets[(call.location,call.column)] = destination;
            _add((from: key(call.from), to: destination, kind: 'calls',
                location: '${call.location}:${call.column+1} [LSP]'));
          }
          continue;
        }
        final owner = call.owner == null ? null : key(call.owner!);
        final receiver = call.receiver;
        String? target;
        if (receiver == null) {
          target = methodOf(owner,call.name) ?? visible(call.name);
        } else if (receiver == 'this') {
          target = methodOf(owner,call.name);
        } else if (receiver == 'super') {
          if (owner != null) target = methodOf(parentOf(owner),call.name);
        } else {
          String? type;
          final hint = call.hint;
          if (hint != null) {
            type = visible(hint);
            if (!classes.containsKey(type)) {
              type = returns[methodOf(owner,hint) ?? type];
            }
          } else {
            var enclosing = owner;
            final visited = <String>{};
            while (enclosing != null && visited.add(enclosing)) {
              final declaring = classes[enclosing];
              if (declaring == null) break;
              final field = declaring.fields[_bare(enclosing)]?[receiver];
              if (field != null) {
                type = libs.resolve(declaring.path,field);
                break;
              }
              enclosing = parentOf(enclosing);
            }
            type ??= visible(receiver);
          }
          target = methodOf(type,call.name);
          if (target == null && hint == null && !receiver.contains('.')) {
            target = visible('$receiver.${call.name}');
          }
        }
        if (target == null) {
          unresolved++;
          continue;
        }
        callTargets[(call.location,call.column)] = target;
        _add((from: key(call.from), to: target, kind: 'calls', location: call.location));
      }
    }
  }
}
