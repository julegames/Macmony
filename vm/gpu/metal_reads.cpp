// Linked into MoltenVK. Two corrections before a shader is translated to Metal.
//
// Names: SPIRV-Cross keeps the names of a shader's variables. A texture that is
// called "sampler", as in HarmonyOS's browser, hides the Metal type of that name.
// The shader then does not compile, and the browser loses its graphics process.
//
// Reading the attachment that is being drawn to:
//
// MoltenVK hands a subpass input to the shader as a texture. When that input is
// also a colour attachment of the same subpass, the texture still holds what was
// there before the pass, so shapes that HarmonyOS counts up triangle by triangle
// come out empty. Metal can read the live pixel instead, and SPIRV-Cross has an
// option for it that MoltenVK leaves off.
//
// virglrenderer marks such shaders by adding MARK to InputAttachmentIndex, and
// has already replaced the index with the number of the colour attachment.
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <string>
#include <unordered_set>
#include <utility>
#include <vector>

extern "C" bool macmony_convert_original(void *self, void *config, void *result, bool, bool, bool);
extern "C" bool macmony_convert(void *self, void *config, void *result, bool, bool, bool) __asm__(
    "__ZN3mvk19SPIRVToMSLConverter7convertERNS_33SPIRVToMSLConversionConfigurationERNS_26SPIRVToMSLConversionResultEbbb");

namespace {
constexpr uint32_t MAGIC = 0x07230203, OP_NAME = 5, OP_FUNCTION = 54, OP_DECORATE = 71;
constexpr uint32_t BINDING = 33, DESCRIPTOR_SET = 34, INPUT_ATTACHMENT_INDEX = 43;
constexpr uint32_t MARK = 0x4d430000, MARK_MASK = 0xffff0000, FRAGMENT = 4;

// Where MoltenVK 1.4.2 keeps things in its SPIRVToMSLConversionConfiguration.
// build.sh accepts no other version, because these are not a public interface.
constexpr size_t FETCH_OPTION = 0x78;  // options.mslOptions.use_framebuffer_fetch_subpasses
constexpr size_t BINDINGS = 0xf8;      // resourceBindings, a std::vector
struct Binding {
    uint32_t stage, type, set, binding, count, buffer, texture, sampler;
    uint8_t rest[0x88 - 8 * sizeof(uint32_t)];
};
static_assert(sizeof(Binding) == 0x88);

struct Input {
    uint32_t id, attachment, set = 0, binding = 0;
};

template <typename F> void decorations(std::vector<uint32_t> &code, F visit)
{
    if (code.size() < 5 || code[0] != MAGIC) return;
    for (size_t i = 5; i < code.size();) {
        const uint32_t length = code[i] >> 16, op = code[i] & 0xffff;
        if (!length || length > code.size() - i || op == OP_FUNCTION) return;
        if (op == OP_DECORATE && length == 4) visit(code[i + 1], code[i + 2], code[i + 3]);
        i += length;
    }
}

// Capitalize variables that are named like a type of Metal.
void rename(std::vector<uint32_t> &code)
{
    static const std::unordered_set<std::string> types = {
        "sampler", "texture1d", "texture1d_array", "texture2d", "texture2d_array", "texture2d_ms",
        "texture2d_ms_array", "texture3d", "texturecube", "texturecube_array", "texture_buffer",
        "depth2d", "depth2d_array", "depth2d_ms", "depth2d_ms_array", "depthcube", "depthcube_array"};
    if (code.size() < 5 || code[0] != MAGIC) return;
    for (size_t i = 5; i < code.size();) {
        const uint32_t length = code[i] >> 16, op = code[i] & 0xffff;
        if (!length || length > code.size() - i || op == OP_FUNCTION) return;
        if (op == OP_NAME && length > 2) {
            auto *name = reinterpret_cast<char *>(&code[i + 2]);
            const size_t room = (length - 2) * sizeof(uint32_t);
            if (types.count(std::string(name, strnlen(name, room)))) name[0] -= 'a' - 'A';
        }
        i += length;
    }
}
}

bool macmony_convert(void *self, void *config, void *result, bool a, bool b, bool c)
{
    // The SPIR-V is the converter's only member.
    auto &code = *static_cast<std::vector<uint32_t> *>(self);
    rename(code);
    std::vector<Input> inputs;
    decorations(code, [&](uint32_t id, uint32_t kind, uint32_t &value) {
        if (kind == INPUT_ATTACHMENT_INDEX && (value & MARK_MASK) == MARK)
            inputs.push_back({id, value & ~MARK_MASK});
    });
    if (inputs.empty()) return macmony_convert_original(self, config, result, a, b, c);

    std::vector<uint32_t> marked = code;
    decorations(code, [&](uint32_t id, uint32_t kind, uint32_t &value) {
        for (auto &input : inputs) {
            if (input.id != id) continue;
            if (kind == INPUT_ATTACHMENT_INDEX) value = input.attachment;
            if (kind == DESCRIPTOR_SET) input.set = value;
            if (kind == BINDING) input.binding = value;
        }
    });

    // The texture slot that MoltenVK picked is what ends up in [[color(n)]].
    auto *bytes = static_cast<uint8_t *>(config);
    std::vector<std::pair<Binding *, uint32_t>> slots;
    for (auto &slot : *reinterpret_cast<std::vector<Binding> *>(bytes + BINDINGS)) {
        for (auto &input : inputs) {
            if (slot.stage != FRAGMENT || slot.set != input.set || slot.binding != input.binding) continue;
            slots.push_back({&slot, slot.texture});
            slot.texture = input.attachment;
        }
    }
    const uint8_t fetch = bytes[FETCH_OPTION];
    bytes[FETCH_OPTION] = 1;
    const bool ok = macmony_convert_original(self, config, result, a, b, c);
    bytes[FETCH_OPTION] = fetch;
    for (auto &[slot, texture] : slots) slot->texture = texture;
    code.swap(marked);
    return ok;
}
