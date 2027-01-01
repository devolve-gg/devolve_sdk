import 'package:yaml/yaml.dart';

(Map<String, dynamic>, String) parseFrontmatter(String source) {
  final normalized = source.replaceAll('\r\n', '\n');
  if (!normalized.startsWith('---\n')) return (<String, dynamic>{}, normalized);
  final end = normalized.indexOf('\n---\n', 4);
  if (end < 0) return (<String, dynamic>{}, normalized);
  final yamlText = normalized.substring(4, end);
  final body = normalized.substring(end + 5);
  final parsed = loadYaml(yamlText);
  if (parsed is YamlMap) {
    return (Map<String, dynamic>.from(parsed), body);
  }
  return (<String, dynamic>{}, body);
}
