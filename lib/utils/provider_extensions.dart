import 'package:flutter/widgets.dart';
import 'package:provider/provider.dart';

/// 安全读取可选注入的 Provider（未在 Widget 树上方挂载时返回 `null` 而非抛出异常）。
extension OptionalProviderRead on BuildContext {
  T? tryRead<T>() {
    try {
      return read<T>();
    } on ProviderNotFoundException {
      return null;
    }
  }

  T? tryWatch<T>() {
    try {
      return watch<T>();
    } on ProviderNotFoundException {
      return null;
    }
  }
}
