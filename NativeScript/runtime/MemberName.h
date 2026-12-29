#ifndef MemberName_h
#define MemberName_h

#include <cstring>
#include <string>

namespace tns {

/// Orders a NUL-terminated name against `length` characters.
inline int compareIdentifiers(const char* nullTerminated,
                              const char* notNullTerminated, size_t length) {
  int result = strncmp(nullTerminated, notNullTerminated, length);
  return (result == 0) ? (int)(strlen(nullTerminated) - length) : result;
}

/// The JS name of a method or a property. Metadata stores only the selector of
/// a method whose JS name follows from it: `setTitle:forState:` is
/// `setTitleForState`. Such a name has no `const char*` of its own; it is
/// compared in place and spelled out only to reach V8 or a message.
///
/// The generator must agree on the derivation (jsNameFromSelector in
/// binarySerializer.cpp), or it stores the name explicitly.
class MemberName {
 public:
  MemberName(const char* text) : text_(text), isSelector_(false) {}

  static MemberName FromSelector(const char* selector) {
    MemberName name(selector);
    name.isSelector_ = true;
    return name;
  }

  /// Negative, zero or positive as this name sorts before, equals or sorts
  /// after the `length` characters at `identifier`.
  int compare(const char* identifier, size_t length) const {
    if (!this->isSelector_) {
      return compareIdentifiers(this->text_, identifier, length);
    }
    // Up to its first colon a selector is spelled like the name.
    size_t matched = 0;
    while (matched < length && this->text_[matched] == identifier[matched] &&
           identifier[matched] != ':' && identifier[matched] != '\0') {
      matched++;
    }
    int difference = 0;
    this->forEachCharacter(matched, [&](char c) {
      difference = matched == length ? 1
                                     : (unsigned char)c -
                                           (unsigned char)identifier[matched++];
      return difference == 0;
    });
    return difference == 0 && matched < length ? -1 : difference;
  }

  bool operator==(const std::string& identifier) const {
    return this->compare(identifier.data(), identifier.length()) == 0;
  }

  std::string str() const {
    if (!this->isSelector_) {
      return this->text_;
    }
    std::string result;
    result.reserve(strlen(this->text_));
    this->forEachCharacter(0, [&](char c) {
      result.push_back(c);
      return true;
    });
    return result;
  }

  /// Calls `body` with the name and its length, without allocating for the
  /// lengths names have in practice.
  template <typename Body>
  auto withCharacters(const Body& body) const {
    size_t length = strlen(this->text_);
    if (!this->isSelector_) {
      return body(this->text_, length);
    }
    char buffer[256];
    if (length > sizeof(buffer)) {
      std::string name = this->str();
      return body(name.data(), name.length());
    }
    size_t size = 0;
    this->forEachCharacter(0, [&](char c) {
      buffer[size++] = c;
      return true;
    });
    return body(buffer, size);
  }

 private:
  /// Skips the first `start` characters, none of them a colon. Stops when
  /// `body` returns false.
  template <typename Body>
  void forEachCharacter(size_t start, const Body& body) const {
    bool isFirst = start == 0;
    bool startsPart = false;
    for (const char* current = this->text_ + start; *current != '\0';
         current++) {
      char c = *current;
      if (c == ':') {
        startsPart = !isFirst;
        continue;
      }
      if (startsPart && c >= 'a' && c <= 'z') {
        c -= 'a' - 'A';
      }
      if (!body(c)) {
        return;
      }
      isFirst = false;
      startsPart = false;
    }
  }

  const char* text_;
  bool isSelector_;
};

}  // namespace tns

#endif /* MemberName_h */
