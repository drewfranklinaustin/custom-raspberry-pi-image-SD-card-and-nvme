/* Minimal ARM64 ELF loader: maps a trusted, self-contained .so and calls
 * int symbol(void). Imports come from the host table below; no TLS or
 * constructors yet. */
#include <elf.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#define DIE(msg) do { fprintf(stderr, "loader: %s\n", msg); exit(1); } while (0)

/* Functions the loader offers to guest libraries. */
static void host_print(const char *text) { printf("guest says: %s\n", text); }

static uint64_t resolve(const char *name) {
    if (!strcmp(name, "host_print")) return (uint64_t)host_print;
    fprintf(stderr, "loader: unknown import %s\n", name);
    exit(1);
}

int main(int argc, char **argv) {
    if (argc != 3) DIE("usage: loader library.so symbol");
    int fd = open(argv[1], O_RDONLY);
    struct stat st;
    if (fd < 0 || fstat(fd, &st) || st.st_size < (off_t)sizeof(Elf64_Ehdr)) DIE("cannot read file");
    unsigned char *file = mmap(NULL, st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
    if (file == MAP_FAILED) DIE("mmap file");

    Elf64_Ehdr *eh = (void *)file;
    if (memcmp(eh->e_ident, ELFMAG, SELFMAG) || eh->e_machine != EM_AARCH64 || eh->e_type != ET_DYN)
        DIE("not an ARM64 shared library");
    Elf64_Phdr *ph = (void *)(file + eh->e_phoff);
    size_t page = sysconf(_SC_PAGESIZE), span = 0;
    for (int i = 0; i < eh->e_phnum; i++) {
        if (ph[i].p_type == PT_TLS) DIE("TLS not supported yet");
        if (ph[i].p_type != PT_LOAD) continue;
        if (ph[i].p_align < page) DIE("segments aligned below this page size");
        size_t end = ph[i].p_vaddr + ph[i].p_memsz;
        if (end > span) span = end;
    }
    span = (span + page - 1) & ~(page - 1);
    unsigned char *base = mmap(NULL, span, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (base == MAP_FAILED) DIE("mmap image");

    Elf64_Dyn *dyn = NULL;
    for (int i = 0; i < eh->e_phnum; i++) {
        if (ph[i].p_type == PT_LOAD) memcpy(base + ph[i].p_vaddr, file + ph[i].p_offset, ph[i].p_filesz);
        if (ph[i].p_type == PT_DYNAMIC) dyn = (void *)(base + ph[i].p_vaddr);
    }
    if (!dyn) DIE("no dynamic section");

    Elf64_Rela *rela = NULL, *plt = NULL; size_t relasz = 0, pltsz = 0;
    Elf64_Sym *sym = NULL; const char *str = NULL; uint32_t *hash = NULL;
    for (; dyn->d_tag != DT_NULL; dyn++) {
        void *p = base + dyn->d_un.d_ptr;
        switch (dyn->d_tag) {
        case DT_RELA: rela = p; break;
        case DT_RELASZ: relasz = dyn->d_un.d_val; break;
        case DT_JMPREL: plt = p; break;
        case DT_PLTRELSZ: pltsz = dyn->d_un.d_val; break;
        case DT_SYMTAB: sym = p; break;
        case DT_STRTAB: str = p; break;
        case DT_HASH: hash = p; break;
        case DT_NEEDED: DIE("library dependencies not supported yet");
        case DT_INIT: case DT_INIT_ARRAY: case DT_RELR:
            DIE("uses a feature not supported yet");
        }
    }
    Elf64_Rela *tables[] = { rela, plt };
    size_t counts[] = { relasz / sizeof *rela, pltsz / sizeof *plt };
    for (int t = 0; t < 2; t++) {
        for (size_t i = 0; i < counts[t]; i++) {
            Elf64_Rela *r = &tables[t][i];
            uint64_t *where = (uint64_t *)(base + r->r_offset);
            uint32_t type = ELF64_R_TYPE(r->r_info);
            if (type == R_AARCH64_RELATIVE) {
                *where = (uint64_t)(base + r->r_addend);
            } else if (type == R_AARCH64_JUMP_SLOT || type == R_AARCH64_GLOB_DAT) {
                if (!sym || !str) DIE("import without a symbol table");
                Elf64_Sym *s = &sym[ELF64_R_SYM(r->r_info)];
                uint64_t target = s->st_shndx == SHN_UNDEF ? resolve(str + s->st_name)
                                                           : (uint64_t)(base + s->st_value);
                *where = target + r->r_addend;
            } else {
                DIE("unsupported relocation");
            }
        }
    }
    for (int i = 0; i < eh->e_phnum; i++) {
        if (ph[i].p_type != PT_LOAD) continue;
        size_t start = ph[i].p_vaddr & ~(page - 1);
        size_t end = (ph[i].p_vaddr + ph[i].p_memsz + page - 1) & ~(page - 1);
        int prot = (ph[i].p_flags & PF_R ? PROT_READ : 0) | (ph[i].p_flags & PF_W ? PROT_WRITE : 0) |
                   (ph[i].p_flags & PF_X ? PROT_EXEC : 0);
        if ((prot & PROT_WRITE) && (prot & PROT_EXEC)) DIE("writable and executable segment");
        if (mprotect(base + start, end - start, prot)) DIE("mprotect");
        if (prot & PROT_EXEC) __builtin___clear_cache((char *)base + start, (char *)base + end);
    }
    if (!hash || !sym || !str) DIE("no symbol hash table (link with --hash-style=sysv)");
    for (uint32_t i = 0; i < hash[1]; i++) {
        if (sym[i].st_shndx != SHN_UNDEF && !strcmp(str + sym[i].st_name, argv[2])) {
            int (*fn)(void) = (int (*)(void))(base + sym[i].st_value);
            printf("%s() = %d\n", argv[2], fn());
            return 0;
        }
    }
    DIE("symbol not found");
}
