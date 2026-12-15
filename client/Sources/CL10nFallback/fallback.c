#include "CL10nFallback.h"

/* Compile-time embedded copy of the single-source English Localizable.strings
 * so a standalone unbundled binary copied away from PauliBot_paulibot.bundle
 * gracefully falls back to English instead of crashing. */
static const unsigned char kEnglishStrings[] = {
#embed "../paulibot/Resources/en.lproj/Localizable.strings"
};

const unsigned char *paulibot_l10n_en_bytes(size_t *out_len) {
    if (out_len != NULL) {
        *out_len = sizeof(kEnglishStrings);
    }
    return kEnglishStrings;
}
