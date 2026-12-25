// SPDX-License-Identifier: MIT
// For development only, off unless the environment variable ML_UPSCALER_FSR4_FORCE says "lite", "rdna2" or "int8".
// AMD's library offers FSR 4 by a list of cards. This answers that question for one of its networks, so that FSR 4 can be
// looked at on a card that could run it but is not on the list. Only this process's memory changes, never the file, which
// AMD lists under the MIT license. AMD supports none of this, and another version of the DLL may well not be recognised.
#include "ml_upscaler.h"

#include <string.h>

// Each network is a class of its own; "does this card run it" is the third virtual function. MSVC's type information
// leads from the class name to the table of virtual functions.
typedef bool (*Supports)(void *, void *);
static const struct {
	const char *type;
	const wchar_t *name;
	const char *label;
} NETWORKS[] = {
	{ ".?AVffxProvider_FSR4@@", nullptr, "" }, // 8-bit floats, needs what only RDNA 4 has
	{ ".?AVffxProvider_FSR4_Int8@@", L"int8", "forced INT8" },
	{ ".?AVffxProvider_FSR4_Int8_Navi2@@", L"rdna2", "forced RDNA 2 INT8" },
	{ ".?AVffxProvider_FSR4Lite_Int8@@", L"lite", "forced Lite INT8" },
};
static const int COUNT = sizeof(NETWORKS) / sizeof(NETWORKS[0]);
static int g_forced = -1;
template <int I> static bool answer(void *, void *) { return I == g_forced; }

static uint8_t *scan(uint8_t *base, size_t step, bool (*match)(uint8_t *, const void *), const void *data) {
	const auto *nt = (const IMAGE_NT_HEADERS *)(base + ((const IMAGE_DOS_HEADER *)base)->e_lfanew);
	const IMAGE_SECTION_HEADER *s = IMAGE_FIRST_SECTION(nt);
	for (int i = 0; i < nt->FileHeader.NumberOfSections; i++, s++) {
		if (s->Characteristics & IMAGE_SCN_MEM_EXECUTE || s->Misc.VirtualSize < 64) {
			continue;
		}
		uint8_t *end = base + s->VirtualAddress + s->Misc.VirtualSize - 64;
		for (uint8_t *p = base + s->VirtualAddress; p < end; p += step) {
			if (match(p, data)) {
				return p;
			}
		}
	}
	return nullptr;
}

const char *fsr_force(HMODULE module) { // "" = nothing is forced
	wchar_t wish[16] = L"";
	const DWORD length = GetEnvironmentVariableW(L"ML_UPSCALER_FSR4_FORCE", wish, 16);
	if (length == 0) {
		return "";
	}
	int chosen = -1;
	for (int i = 0; i < COUNT; i++) {
		if (length < 16 && NETWORKS[i].name && _wcsicmp(wish, NETWORKS[i].name) == 0) {
			chosen = i;
		}
	}
	if (chosen < 0) {
		report("ML_UPSCALER_FSR4_FORCE takes lite, rdna2 or int8\n");
		return "";
	}
	uint8_t *base = (uint8_t *)module;
	void **entries[COUNT] = {};
	for (int i = 0; i < COUNT; i++) {
		uint8_t *name = scan(base, 8, [](uint8_t *p, const void *d) { return strncmp((char *)p, (const char *)d, 48) == 0; }, NETWORKS[i].type);
		struct Find {
			uint32_t descriptor;
			uint8_t *base;
		} find = { name ? (uint32_t)(name - 16 - base) : 0, base };
		uint8_t *locator = !name ? nullptr : scan(base, 4, [](uint8_t *p, const void *d) {
			const auto *u = (const uint32_t *)p;
			const auto *f = (const Find *)d;
			return u[0] == 1 && u[1] == 0 && u[3] == f->descriptor && u[5] == (uint32_t)(p - f->base);
		}, &find);
		uint8_t *slot = !locator ? nullptr : scan(base, 8, [](uint8_t *p, const void *d) { return *(const void **)p == d; }, locator);
		if (!slot) {
			report("FSR 4 not forced: this version of AMD's library is not known\n");
			return "";
		}
		entries[i] = (void **)(slot + 8) + 2;
	}
	g_forced = chosen;
	const Supports answers[COUNT] = { answer<0>, answer<1>, answer<2>, answer<3> };
	for (int i = 0; i < COUNT; i++) {
		DWORD before;
		if (!VirtualProtect(entries[i], sizeof(void *), PAGE_READWRITE, &before)) {
			report("FSR 4 not forced: Windows error %lu\n", GetLastError());
			return "";
		}
		*entries[i] = (void *)answers[i];
		VirtualProtect(entries[i], sizeof(void *), before, &before);
	}
	report("FSR 4: %s network, not supported by AMD on this card\n", NETWORKS[chosen].label);
	return NETWORKS[chosen].label;
}
