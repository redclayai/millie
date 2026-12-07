// Millie "Import from your old browser". See mori_import.h.

#ifdef UNSAFE_BUFFERS_BUILD
#pragma allow_unsafe_buffers
#pragma allow_unsafe_libc_calls
#endif

#import "chrome/browser/ui/mori/mori_import.h"

#import <CommonCrypto/CommonCrypto.h>
#import <Foundation/Foundation.h>
#import <Security/Security.h>

#include <cstdint>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

#include "base/files/file_path.h"
#include "base/files/file_util.h"
#include "base/functional/callback_helpers.h"
#include "base/json/json_reader.h"
#include "base/strings/sys_string_conversions.h"
#include "base/strings/utf_string_conversions.h"
#include "base/time/time.h"
#include "base/uuid.h"
#include "base/values.h"
#include "chrome/browser/autofill/personal_data_manager_factory.h"
#include "chrome/browser/password_manager/factories/profile_password_store_factory.h"
#include "chrome/browser/profiles/profile.h"
#include "chrome/browser/ui/mori/mori_chrome_hooks.h"
#include "components/autofill/core/browser/data_manager/payments/payments_data_manager.h"
#include "components/autofill/core/browser/data_manager/personal_data_manager.h"
#include "components/autofill/core/browser/data_model/payments/credit_card.h"
#include "components/autofill/core/browser/field_types.h"
#include "components/keyed_service/core/service_access_type.h"
#include "components/password_manager/core/browser/password_form.h"
#include "components/password_manager/core/browser/password_store/password_store_interface.h"
#include "components/password_manager/core/browser/password_store/stored_credential.h"
#include "content/public/browser/storage_partition.h"
#include "net/cookies/canonical_cookie.h"
#include "net/cookies/cookie_constants.h"
#include "net/cookies/cookie_options.h"
#include "services/network/public/mojom/cookie_manager.mojom.h"
#include "sql/database.h"
#include "sql/statement.h"
#include "url/gurl.h"

namespace {

// Reuse an allowlisted sql metrics tag (sql/histograms.xml); the tag is only a
// UMA label, and the importer conceptually belongs with FirefoxImporter.
constexpr sql::Database::Tag kImportTag{"FirefoxImporter"};

// A Chromium-family browser Millie can import from.
struct SourceBrowser {
  const char* id;
  const char* name;
  // Relative to ~/Library/Application Support.
  const char* relative_data_dir;
  // macOS Keychain generic-password service holding the AES key.
  const char* keychain_service;
};

const SourceBrowser kBrowsers[] = {
    {"chrome", "Google Chrome", "Google/Chrome", "Chrome Safe Storage"},
    {"brave", "Brave", "BraveSoftware/Brave-Browser", "Brave Safe Storage"},
    {"edge", "Microsoft Edge", "Microsoft Edge",
     "Microsoft Edge Safe Storage"},
    {"arc", "Arc", "Arc/User Data", "Arc Safe Storage"},
    {"vivaldi", "Vivaldi", "Vivaldi", "Vivaldi Safe Storage"},
    {"chromium", "Chromium", "Chromium", "Chromium Safe Storage"},
};

const SourceBrowser* FindBrowser(const std::string& id) {
  for (const auto& b : kBrowsers) {
    if (id == b.id) {
      return &b;
    }
  }
  return nullptr;
}

base::FilePath AppSupportDir() {
  NSString* dir = NSSearchPathForDirectoriesInDomains(
                      NSApplicationSupportDirectory, NSUserDomainMask, YES)
                      .firstObject;
  return base::FilePath(base::SysNSStringToUTF8(dir ?: @""));
}

// Chrome timestamps are microseconds since the Windows epoch (1601-01-01).
base::Time TimeFromChrome(int64_t micros) {
  if (micros <= 0) {
    return base::Time();
  }
  return base::Time::FromDeltaSinceWindowsEpoch(base::Microseconds(micros));
}

NSDate* NSDateFromChrome(int64_t micros) {
  if (micros <= 0) {
    return [NSDate dateWithTimeIntervalSince1970:0];
  }
  // Windows-epoch micros → Unix seconds.
  double unix_seconds = (static_cast<double>(micros) - 11644473600000000.0) /
                        1000000.0;
  return [NSDate dateWithTimeIntervalSince1970:unix_seconds];
}

// Copy a possibly-live SQLite file to a temp path so a running source browser
// doesn't block the read. Returns an empty path on failure.
base::FilePath CopyToTemp(const base::FilePath& src) {
  if (!base::PathExists(src)) {
    return base::FilePath();
  }
  base::FilePath tmp;
  if (!base::CreateTemporaryFile(&tmp)) {
    return base::FilePath();
  }
  if (!base::CopyFile(src, tmp)) {
    base::DeleteFile(tmp);
    return base::FilePath();
  }
  // Bring the WAL sidecar along if present so recent writes are visible.
  base::FilePath wal_src(src.value() + "-wal");
  if (base::PathExists(wal_src)) {
    base::CopyFile(wal_src, base::FilePath(tmp.value() + "-wal"));
  }
  base::FilePath shm_src(src.value() + "-shm");
  if (base::PathExists(shm_src)) {
    base::CopyFile(shm_src, base::FilePath(tmp.value() + "-shm"));
  }
  return tmp;
}

// ---- macOS Safe Storage decryption --------------------------------------

// The source browser's AES key, derived from its Keychain "Safe Storage"
// secret. Empty if the item is absent or the user denied Keychain access.
std::string DeriveAesKey(const char* keychain_service) {
  @autoreleasepool {
    NSDictionary* query = @{
      (__bridge id)kSecClass : (__bridge id)kSecClassGenericPassword,
      (__bridge id)kSecAttrService :
          [NSString stringWithUTF8String:keychain_service],
      (__bridge id)kSecReturnData : @YES,
      (__bridge id)kSecMatchLimit : (__bridge id)kSecMatchLimitOne,
    };
    CFTypeRef result = nullptr;
    OSStatus status =
        SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    if (status != errSecSuccess || !result) {
      if (result) {
        CFRelease(result);
      }
      return std::string();
    }
    NSData* secret = (__bridge_transfer NSData*)result;
    uint8_t key[16] = {0};
    const char* salt = "saltysalt";
    if (CCKeyDerivationPBKDF(
            kCCPBKDF2, static_cast<const char*>(secret.bytes), secret.length,
            reinterpret_cast<const uint8_t*>(salt), 9, kCCPRFHmacAlgSHA1, 1003,
            key, sizeof(key)) != kCCSuccess) {
      return std::string();
    }
    return std::string(reinterpret_cast<char*>(key), sizeof(key));
  }
}

// Decrypt a Chromium "v10" AES-128-CBC blob. Returns the plaintext bytes, or
// the input verbatim when it carries no version prefix (legacy plaintext).
std::string DecryptValue(const std::string& aes_key,
                         const std::string& ciphertext) {
  if (ciphertext.size() < 3 || ciphertext.compare(0, 3, "v10") != 0) {
    return ciphertext;  // Not encrypted (or unknown scheme): pass through.
  }
  if (aes_key.size() != 16) {
    return std::string();
  }
  std::string body = ciphertext.substr(3);
  if (body.empty() || (body.size() % 16) != 0) {
    return std::string();
  }
  uint8_t iv[16];
  memset(iv, ' ', sizeof(iv));  // Chromium uses 16 spaces as the IV.
  std::string out(body.size() + 16, '\0');
  size_t moved = 0;
  CCCryptorStatus st = CCCrypt(
      kCCDecrypt, kCCAlgorithmAES128, kCCOptionPKCS7Padding, aes_key.data(),
      aes_key.size(), iv, body.data(), body.size(), out.data(), out.size(),
      &moved);
  if (st != kCCSuccess) {
    return std::string();
  }
  out.resize(moved);
  return out;
}

// Recent macOS Chrome prepends a 32-byte SHA-256(host_key) to the decrypted
// cookie value; strip it when present so the stored value is clean.
std::string StripCookieDomainHash(std::string plaintext,
                                  const std::string& host_key) {
  if (plaintext.size() < 32) {
    return plaintext;
  }
  uint8_t digest[CC_SHA256_DIGEST_LENGTH];
  CC_SHA256(host_key.data(), static_cast<CC_LONG>(host_key.size()), digest);
  if (memcmp(plaintext.data(), digest, 32) == 0) {
    return plaintext.substr(32);
  }
  return plaintext;
}

// ---- Per-store importers -------------------------------------------------

int ImportPasswords(const base::FilePath& profile_dir,
                    const std::string& aes_key,
                    Profile* target,
                    std::vector<std::string>* errors) {
  base::FilePath tmp = CopyToTemp(profile_dir.Append("Login Data"));
  if (tmp.empty()) {
    return 0;
  }
  scoped_refptr<password_manager::PasswordStoreInterface> store =
      ProfilePasswordStoreFactory::GetForProfile(
          target, ServiceAccessType::EXPLICIT_ACCESS);
  int count = 0;
  {
    sql::Database db(kImportTag);
    if (db.Open(tmp)) {
      sql::Statement s(db.GetUniqueStatement(
          "SELECT origin_url, username_value, password_value, signon_realm, "
          "date_created, blacklisted_by_user FROM logins"));
      while (store && s.is_valid() && s.Step()) {
        std::string origin = s.ColumnString(0);
        std::string enc = s.ColumnString(2);
        std::string password = DecryptValue(aes_key, enc);
        bool blocked = s.ColumnInt(5) != 0;
        if (password.empty() && !blocked) {
          continue;  // couldn't decrypt and it's not a "never save" entry
        }
        password_manager::StoredCredential cred;
        cred.scheme = password_manager::PasswordForm::Scheme::kHtml;
        cred.signon_realm = s.ColumnString(3);
        cred.url = GURL(origin);
        cred.username_value = base::UTF8ToUTF16(s.ColumnString(1));
        cred.password_value = password_manager::PasswordString(base::UTF8ToUTF16(password));
        cred.date_created = TimeFromChrome(s.ColumnInt64(4));
        cred.blocked_by_user = blocked;
        cred.in_store = password_manager::PasswordForm::Store::kProfileStore;
        store->AddLogin(std::move(cred));
        ++count;
      }
    } else {
      errors->push_back("passwords: could not open Login Data");
    }
  }
  base::DeleteFile(tmp);
  return count;
}

int ImportCookies(const base::FilePath& profile_dir,
                  const std::string& aes_key,
                  Profile* target,
                  std::vector<std::string>* errors) {
  base::FilePath tmp = CopyToTemp(profile_dir.Append("Cookies"));
  if (tmp.empty()) {
    // Some browsers keep it under Network/.
    tmp = CopyToTemp(profile_dir.Append("Network").Append("Cookies"));
  }
  if (tmp.empty()) {
    return 0;
  }
  content::StoragePartition* partition = target->GetDefaultStoragePartition();
  network::mojom::CookieManager* cm =
      partition ? partition->GetCookieManagerForBrowserProcess() : nullptr;
  int count = 0;
  {
    sql::Database db(kImportTag);
    if (db.Open(tmp) && cm) {
      sql::Statement s(db.GetUniqueStatement(
          "SELECT host_key, name, encrypted_value, path, expires_utc, "
          "is_secure, is_httponly, samesite, creation_utc, source_port, "
          "source_scheme FROM cookies"));
      net::CookieOptions options = net::CookieOptions::MakeAllInclusive();
      while (s.is_valid() && s.Step()) {
        std::string host = s.ColumnString(0);
        std::string value =
            StripCookieDomainHash(DecryptValue(aes_key, s.ColumnString(2)),
                                  host);
        if (value.empty()) {
          continue;
        }
        base::Time creation = TimeFromChrome(s.ColumnInt64(8));
        base::Time expires = TimeFromChrome(s.ColumnInt64(4));
        bool secure = s.ColumnInt(5) != 0;
        std::string clean_host =
            host.empty() || host[0] != '.' ? host : host.substr(1);
        GURL source_url((secure ? "https://" : "http://") + clean_host + "/");
        std::unique_ptr<net::CanonicalCookie> cookie =
            net::CanonicalCookie::FromStorage(
                s.ColumnString(1), value, host, s.ColumnString(3), creation,
                expires, /*last_access=*/creation, /*last_update=*/creation,
                secure, s.ColumnInt(6) != 0,
                static_cast<net::CookieSameSite>(s.ColumnInt(7)),
                net::COOKIE_PRIORITY_DEFAULT,
                /*partition_key=*/std::nullopt,
                static_cast<net::CookieSourceScheme>(s.ColumnInt(10)),
                s.ColumnInt(9), net::CookieSourceType::kOther,
                net::CanonicalCookieFromStorageCallSite::kCookieManager);
        if (!cookie) {
          continue;
        }
        cm->SetCanonicalCookie(*cookie, source_url, options, base::DoNothing());
        ++count;
      }
    } else if (!cm) {
      errors->push_back("cookies: no cookie manager for target profile");
    } else {
      errors->push_back("cookies: could not open Cookies DB");
    }
  }
  base::DeleteFile(tmp);
  return count;
}

int ImportCards(const base::FilePath& profile_dir,
                const std::string& aes_key,
                Profile* target,
                std::vector<std::string>* errors) {
  base::FilePath tmp = CopyToTemp(profile_dir.Append("Web Data"));
  if (tmp.empty()) {
    return 0;
  }
  autofill::PersonalDataManager* pdm =
      autofill::PersonalDataManagerFactory::GetForBrowserContext(target);
  int count = 0;
  {
    sql::Database db(kImportTag);
    if (db.Open(tmp) && pdm) {
      sql::Statement s(db.GetUniqueStatement(
          "SELECT name_on_card, expiration_month, expiration_year, "
          "card_number_encrypted FROM credit_cards"));
      while (s.is_valid() && s.Step()) {
        std::string number = DecryptValue(aes_key, s.ColumnString(3));
        if (number.empty()) {
          continue;
        }
        // M152: CreditCard(guid, origin) lost its origin argument.
        autofill::CreditCard card(
            base::Uuid::GenerateRandomV4().AsLowercaseString());
        card.SetRawInfo(autofill::CREDIT_CARD_NAME_FULL,
                        base::UTF8ToUTF16(s.ColumnString(0)));
        int month = s.ColumnInt(1);
        int year = s.ColumnInt(2);
        if (month > 0) {
          card.SetExpirationMonth(month);
        }
        if (year > 0) {
          card.SetExpirationYear(year);
        }
        card.SetNumber(base::UTF8ToUTF16(number));
        pdm->payments_data_manager().AddCreditCard(card);
        ++count;
      }
    } else if (!pdm) {
      errors->push_back("cards: no personal data manager for target profile");
    } else {
      errors->push_back("cards: could not open Web Data DB");
    }
  }
  base::DeleteFile(tmp);
  return count;
}

// Recursively flatten a Bookmarks JSON node into {url,title} dictionaries.
void FlattenBookmarkNode(const base::DictValue& node, NSMutableArray* out) {
  const std::string* type = node.FindString("type");
  if (type && *type == "url") {
    const std::string* url = node.FindString("url");
    const std::string* name = node.FindString("name");
    if (url && !url->empty()) {
      [out addObject:@{
        @"url" : base::SysUTF8ToNSString(*url),
        @"title" : base::SysUTF8ToNSString(name ? *name : *url),
      }];
    }
    return;
  }
  const base::ListValue* children = node.FindList("children");
  if (children) {
    for (const base::Value& child : *children) {
      if (child.is_dict()) {
        FlattenBookmarkNode(child.GetDict(), out);
      }
    }
  }
}

// Arc: pinned tabs/favorites (Arc's equivalent of bookmarks) live in a bespoke
// StorableSidebar.json at the Arc app-support root — Arc never writes the
// Chromium Bookmarks file, so the generic reader above finds nothing. The
// sidebar's `items` is a FLAT list that alternates id strings with item
// objects; a bookmarkable item has data.tab.savedURL. The item's own `title`
// is the user's rename (preferred); fall back to the tab's savedTitle, then the
// URL. The sidebar spans all Spaces, so this imports every pinned tab at once.
void ReadArcBookmarks(const base::FilePath& sidebar_json, NSMutableArray* out) {
  std::string json;
  if (!base::ReadFileToString(sidebar_json, &json)) {
    return;
  }
  std::optional<base::DictValue> parsed =
      base::JSONReader::ReadDict(json, base::JSON_PARSE_RFC);
  if (!parsed) {
    return;
  }
  const base::DictValue* sidebar = parsed->FindDict("sidebar");
  if (!sidebar) {
    return;
  }
  const base::ListValue* containers = sidebar->FindList("containers");
  if (!containers) {
    return;
  }
  for (const base::Value& container : *containers) {
    if (!container.is_dict()) {
      continue;
    }
    const base::ListValue* items = container.GetDict().FindList("items");
    if (!items) {
      continue;
    }
    for (const base::Value& item : *items) {
      if (!item.is_dict()) {
        continue;  // skip the interleaved id strings
      }
      const base::DictValue& it = item.GetDict();
      const base::DictValue* data = it.FindDict("data");
      if (!data) {
        continue;
      }
      const base::DictValue* tab = data->FindDict("tab");
      if (!tab) {
        continue;  // folders, lists, welcomeToArc — not bookmarks
      }
      const std::string* url = tab->FindString("savedURL");
      if (!url || url->empty()) {
        continue;
      }
      const std::string* item_title = it.FindString("title");
      const std::string* saved_title = tab->FindString("savedTitle");
      std::string title = (item_title && !item_title->empty()) ? *item_title
                          : saved_title                        ? *saved_title
                                                               : *url;
      [out addObject:@{
        @"url" : base::SysUTF8ToNSString(*url),
        @"title" : base::SysUTF8ToNSString(title),
      }];
    }
  }
}

// ---- Firefox / Safari (bookmarks + history only) ---------------------------

// Firefox stores PRTime: microseconds since the Unix epoch.
NSDate* NSDateFromPRTime(int64_t micros) {
  return [NSDate dateWithTimeIntervalSince1970:static_cast<double>(micros) /
                                               1000000.0];
}

// Safari stores CFAbsoluteTime: seconds since 2001-01-01 (Cocoa reference date).
NSDate* NSDateFromCFAbsolute(double seconds) {
  return [NSDate dateWithTimeIntervalSinceReferenceDate:seconds];
}

// Firefox: bookmarks (moz_bookmarks type=1 joined to moz_places) from
// places.sqlite, appended as {url,title}.
void ReadFirefoxBookmarks(const base::FilePath& profile_dir,
                          NSMutableArray* out) {
  base::FilePath tmp = CopyToTemp(profile_dir.Append("places.sqlite"));
  if (tmp.empty()) {
    return;
  }
  {
    sql::Database db(kImportTag);
    if (db.Open(tmp)) {
      sql::Statement s(db.GetUniqueStatement(
          "SELECT p.url, COALESCE(NULLIF(b.title, ''), NULLIF(p.title, ''), "
          "p.url) FROM moz_bookmarks b JOIN moz_places p ON b.fk = p.id "
          "WHERE b.type = 1 AND (p.url LIKE 'http://%' OR "
          "p.url LIKE 'https://%')"));
      while (s.is_valid() && s.Step()) {
        [out addObject:@{
          @"url" : base::SysUTF8ToNSString(s.ColumnString(0)),
          @"title" : base::SysUTF8ToNSString(s.ColumnString(1)),
        }];
      }
    }
  }
  base::DeleteFile(tmp);
}

// Firefox: history from moz_places, newest first.
void ReadFirefoxHistory(const base::FilePath& profile_dir,
                        NSInteger limit,
                        NSMutableArray* out) {
  base::FilePath tmp = CopyToTemp(profile_dir.Append("places.sqlite"));
  if (tmp.empty()) {
    return;
  }
  {
    sql::Database db(kImportTag);
    if (db.Open(tmp)) {
      sql::Statement s(db.GetUniqueStatement(
          "SELECT url, title, visit_count, last_visit_date FROM moz_places "
          "WHERE hidden = 0 AND last_visit_date IS NOT NULL AND "
          "(url LIKE 'http://%' OR url LIKE 'https://%') "
          "ORDER BY last_visit_date DESC LIMIT ?"));
      s.BindInt64(0, limit > 0 ? limit : 5000);
      while (s.is_valid() && s.Step()) {
        [out addObject:@{
          @"url" : base::SysUTF8ToNSString(s.ColumnString(0)),
          @"title" : base::SysUTF8ToNSString(s.ColumnString(1)),
          @"visitCount" : @(s.ColumnInt(2)),
          @"lastVisited" : NSDateFromPRTime(s.ColumnInt64(3)),
        }];
      }
    }
  }
  base::DeleteFile(tmp);
}

// Safari: recursively flatten a Bookmarks.plist node into {url,title}.
void FlattenSafariBookmarkNode(NSDictionary* node, NSMutableArray* out) {
  NSString* type = [node[@"WebBookmarkType"] isKindOfClass:[NSString class]]
                       ? node[@"WebBookmarkType"]
                       : nil;
  if ([type isEqualToString:@"WebBookmarkTypeLeaf"]) {
    NSString* url = [node[@"URLString"] isKindOfClass:[NSString class]]
                        ? node[@"URLString"]
                        : nil;
    if (url.length == 0) {
      return;
    }
    NSDictionary* uri =
        [node[@"URIDictionary"] isKindOfClass:[NSDictionary class]]
            ? node[@"URIDictionary"]
            : nil;
    NSString* title =
        [uri[@"title"] isKindOfClass:[NSString class]] ? uri[@"title"] : nil;
    [out addObject:@{
      @"url" : url,
      @"title" : title.length > 0 ? title : url,
    }];
    return;
  }
  // Skip the Reading List (not bookmarks).
  if ([node[@"Title"] isEqual:@"com.apple.ReadingList"]) {
    return;
  }
  NSArray* children = [node[@"Children"] isKindOfClass:[NSArray class]]
                          ? node[@"Children"]
                          : nil;
  for (id child in children) {
    if ([child isKindOfClass:[NSDictionary class]]) {
      FlattenSafariBookmarkNode(child, out);
    }
  }
}

// Safari: history from History.db (history_items + history_visits).
void ReadSafariHistory(const base::FilePath& safari_dir,
                       NSInteger limit,
                       NSMutableArray* out) {
  base::FilePath tmp = CopyToTemp(safari_dir.Append("History.db"));
  if (tmp.empty()) {
    return;
  }
  {
    sql::Database db(kImportTag);
    if (db.Open(tmp)) {
      sql::Statement s(db.GetUniqueStatement(
          "SELECT i.url, v.title, COUNT(*), MAX(v.visit_time) "
          "FROM history_items i JOIN history_visits v ON v.history_item = i.id "
          "WHERE i.url LIKE 'http://%' OR i.url LIKE 'https://%' "
          "GROUP BY i.id ORDER BY MAX(v.visit_time) DESC LIMIT ?"));
      s.BindInt64(0, limit > 0 ? limit : 5000);
      while (s.is_valid() && s.Step()) {
        [out addObject:@{
          @"url" : base::SysUTF8ToNSString(s.ColumnString(0)),
          @"title" : base::SysUTF8ToNSString(s.ColumnString(1)),
          @"visitCount" : @(s.ColumnInt(2)),
          @"lastVisited" : NSDateFromCFAbsolute(s.ColumnDouble(3)),
        }];
      }
    }
  }
  base::DeleteFile(tmp);
}

}  // namespace

@implementation MoriImport

+ (NSArray<NSDictionary*>*)detectBrowsers {
  base::FilePath app_support = AppSupportDir();
  NSMutableArray* result = [NSMutableArray array];
  for (const auto& b : kBrowsers) {
    base::FilePath data_dir = app_support.AppendASCII(b.relative_data_dir);
    if (!base::PathExists(data_dir)) {
      continue;
    }
    // Enumerate profiles from Local State's info cache; fall back to "Default".
    NSMutableArray* profiles = [NSMutableArray array];
    base::FilePath local_state = data_dir.Append("Local State");
    std::string json;
    if (base::ReadFileToString(local_state, &json)) {
      std::optional<base::DictValue> parsed =
          base::JSONReader::ReadDict(json, base::JSON_PARSE_RFC);
      if (parsed) {
        const base::DictValue* cache =
            parsed->FindDictByDottedPath("profile.info_cache");
        if (cache) {
          for (const auto [dir, info] : *cache) {
            if (!info.is_dict()) {
              continue;
            }
            if (!base::PathExists(data_dir.AppendASCII(dir))) {
              continue;
            }
            const std::string* name = info.GetDict().FindString("name");
            [profiles addObject:@{
              @"dir" : base::SysUTF8ToNSString(dir),
              @"name" : base::SysUTF8ToNSString(name && !name->empty()
                                                    ? *name
                                                    : dir),
            }];
          }
        }
      }
    }
    if (profiles.count == 0 &&
        base::PathExists(data_dir.Append("Default"))) {
      [profiles addObject:@{@"dir" : @"Default", @"name" : @"Default"}];
    }
    if (profiles.count == 0) {
      continue;
    }
    [result addObject:@{
      @"id" : [NSString stringWithUTF8String:b.id],
      @"name" : [NSString stringWithUTF8String:b.name],
      @"dataDir" : base::SysUTF8ToNSString(data_dir.value()),
      @"profiles" : profiles,
    }];
  }
  // Firefox: one "profile" per Profiles/<id>.<name> dir that has places.sqlite.
  {
    base::FilePath ff_dir =
        app_support.AppendASCII("Firefox").AppendASCII("Profiles");
    NSString* ff_path = base::SysUTF8ToNSString(ff_dir.value());
    NSArray<NSString*>* entries = [[NSFileManager defaultManager]
        contentsOfDirectoryAtPath:ff_path
                            error:nil];
    NSMutableArray* ff_profiles = [NSMutableArray array];
    for (NSString* entry in entries) {
      base::FilePath places = ff_dir.Append(base::SysNSStringToUTF8(entry))
                                  .Append("places.sqlite");
      if (!base::PathExists(places)) {
        continue;
      }
      // "abcd1234.default-release" -> "default-release".
      NSRange dot = [entry rangeOfString:@"."];
      NSString* label = (dot.location != NSNotFound &&
                         dot.location + 1 < entry.length)
                            ? [entry substringFromIndex:dot.location + 1]
                            : entry;
      [ff_profiles addObject:@{@"dir" : entry, @"name" : label}];
    }
    if (ff_profiles.count > 0) {
      [result addObject:@{
        @"id" : @"firefox",
        @"name" : @"Firefox",
        @"dataDir" : ff_path,
        @"profiles" : ff_profiles,
      }];
    }
  }

  // Safari: single profile at ~/Library/Safari. dataDir is ~/Library and the
  // profile dir is "Safari" so readers can do dataDir/profileDir like the rest.
  // The dir's contents are TCC-protected: without Full Disk Access it can't be
  // listed, so flag that via "limited"/"note" (still returned so the UI can
  // explain instead of silently hiding Safari).
  {
    base::FilePath library = app_support.DirName();
    base::FilePath safari_dir = library.AppendASCII("Safari");
    NSString* safari_path = base::SysUTF8ToNSString(safari_dir.value());
    BOOL is_dir = NO;
    if ([[NSFileManager defaultManager] fileExistsAtPath:safari_path
                                             isDirectory:&is_dir] &&
        is_dir) {
      BOOL readable = [[NSFileManager defaultManager]
                          contentsOfDirectoryAtPath:safari_path
                                              error:nil] != nil;
      NSMutableDictionary* entry = [@{
        @"id" : @"safari",
        @"name" : @"Safari",
        @"dataDir" : base::SysUTF8ToNSString(library.value()),
        @"profiles" : @[ @{@"dir" : @"Safari", @"name" : @"Default"} ],
      } mutableCopy];
      if (!readable) {
        entry[@"limited"] = @YES;
        entry[@"note"] =
            @"Safari's data is protected by macOS. Grant Millie Full Disk "
            @"Access in System Settings > Privacy & Security, then relaunch "
            @"Millie, to import Safari bookmarks and history.";
      }
      [result addObject:entry];
    }
  }
  [result sortUsingComparator:^NSComparisonResult(NSDictionary* a,
                                                  NSDictionary* b) {
    return [a[@"name"] compare:b[@"name"]];
  }];
  return result;
}

+ (NSArray<NSDictionary*>*)readHistoryForDataDir:(NSString*)dataDir
                                      profileDir:(NSString*)profileDir
                                           limit:(NSInteger)limit {
  base::FilePath dir = base::FilePath(base::SysNSStringToUTF8(dataDir))
                           .Append(base::SysNSStringToUTF8(profileDir));
  if (base::PathExists(dir.Append("places.sqlite"))) {  // Firefox
    NSMutableArray* ff = [NSMutableArray array];
    ReadFirefoxHistory(dir, limit, ff);
    return ff;
  }
  if (base::PathExists(dir.Append("History.db"))) {  // Safari
    NSMutableArray* sf = [NSMutableArray array];
    ReadSafariHistory(dir, limit, sf);
    return sf;
  }
  base::FilePath tmp = CopyToTemp(dir.Append("History"));
  if (tmp.empty()) {
    return @[];
  }
  NSMutableArray* out = [NSMutableArray array];
  {
    sql::Database db(kImportTag);
    if (db.Open(tmp)) {
      sql::Statement s(db.GetUniqueStatement(
          "SELECT url, title, visit_count, last_visit_time FROM urls "
          "WHERE hidden = 0 ORDER BY last_visit_time DESC LIMIT ?"));
      s.BindInt64(0, limit > 0 ? limit : 5000);
      while (s.is_valid() && s.Step()) {
        [out addObject:@{
          @"url" : base::SysUTF8ToNSString(s.ColumnString(0)),
          @"title" : base::SysUTF8ToNSString(s.ColumnString(1)),
          @"visitCount" : @(s.ColumnInt(2)),
          @"lastVisited" : NSDateFromChrome(s.ColumnInt64(3)),
        }];
      }
    }
  }
  base::DeleteFile(tmp);
  return out;
}

+ (NSArray<NSDictionary*>*)readBookmarksForDataDir:(NSString*)dataDir
                                        profileDir:(NSString*)profileDir {
  base::FilePath dir = base::FilePath(base::SysNSStringToUTF8(dataDir))
                           .Append(base::SysNSStringToUTF8(profileDir));
  if (base::PathExists(dir.Append("places.sqlite"))) {  // Firefox
    NSMutableArray* ff = [NSMutableArray array];
    ReadFirefoxBookmarks(dir, ff);
    return ff;
  }
  if (base::PathExists(dir.Append("Bookmarks.plist"))) {  // Safari
    NSDictionary* plist_root = [NSDictionary
        dictionaryWithContentsOfFile:base::SysUTF8ToNSString(
                                         dir.Append("Bookmarks.plist").value())];
    NSMutableArray* sf = [NSMutableArray array];
    if (plist_root) {
      FlattenSafariBookmarkNode(plist_root, sf);
    }
    return sf;
  }
  // Arc: bookmarks live in StorableSidebar.json at the Arc app root. dataDir is
  // ".../Arc/User Data", so the sidebar sits one level up from it. No other
  // Chromium browser has this file, so its presence is a safe Arc signal.
  base::FilePath arc_sidebar = base::FilePath(base::SysNSStringToUTF8(dataDir))
                                   .DirName()
                                   .Append("StorableSidebar.json");
  if (base::PathExists(arc_sidebar)) {
    NSMutableArray* arc = [NSMutableArray array];
    ReadArcBookmarks(arc_sidebar, arc);
    return arc;
  }
  std::string json;
  if (!base::ReadFileToString(dir.Append("Bookmarks"), &json)) {
    return @[];
  }
  std::optional<base::DictValue> parsed =
      base::JSONReader::ReadDict(json, base::JSON_PARSE_RFC);
  if (!parsed) {
    return @[];
  }
  const base::DictValue* roots = parsed->FindDict("roots");
  if (!roots) {
    return @[];
  }
  NSMutableArray* out = [NSMutableArray array];
  for (const auto [key, value] : *roots) {
    if (value.is_dict()) {
      FlattenBookmarkNode(value.GetDict(), out);
    }
  }
  return out;
}

+ (NSDictionary*)importEncryptedFromDataDir:(NSString*)dataDir
                                 profileDir:(NSString*)profileDir
                                  browserId:(NSString*)browserId
                                      types:(NSArray<NSString*>*)types
                             intoProfileKey:(NSString*)profileKey {
  std::string id = base::SysNSStringToUTF8(browserId);
  const SourceBrowser* browser = FindBrowser(id);
  Profile* target = mori::ProfileForKey(base::SysNSStringToUTF8(profileKey));
  std::vector<std::string> errors;
  int passwords = 0, cookies = 0, cards = 0;

  if (!browser) {
    errors.push_back("unknown browser id");
  } else if (!target) {
    errors.push_back("target profile unavailable");
  } else {
    base::FilePath profile_dir =
        base::FilePath(base::SysNSStringToUTF8(dataDir))
            .Append(base::SysNSStringToUTF8(profileDir));
    std::string aes_key = DeriveAesKey(browser->keychain_service);
    bool need_key = [types containsObject:@"passwords"] ||
                    [types containsObject:@"cookies"] ||
                    [types containsObject:@"cards"];
    if (need_key && aes_key.empty()) {
      errors.push_back(
          "Keychain access to the source browser's Safe Storage was denied "
          "or unavailable — encrypted data could not be decrypted.");
    } else {
      if ([types containsObject:@"passwords"]) {
        passwords = ImportPasswords(profile_dir, aes_key, target, &errors);
      }
      if ([types containsObject:@"cookies"]) {
        cookies = ImportCookies(profile_dir, aes_key, target, &errors);
      }
      if ([types containsObject:@"cards"]) {
        cards = ImportCards(profile_dir, aes_key, target, &errors);
      }
    }
  }

  NSMutableArray* nserrors = [NSMutableArray array];
  for (const auto& e : errors) {
    [nserrors addObject:base::SysUTF8ToNSString(e)];
  }
  NSLog(@"MORI import: browser=%s passwords=%d cookies=%d cards=%d errors=%lu",
        id.c_str(), passwords, cookies, cards,
        (unsigned long)nserrors.count);
  return @{
    @"passwords" : @(passwords),
    @"cookies" : @(cookies),
    @"cards" : @(cards),
    @"errors" : nserrors,
  };
}

@end
