# Native helpers that keep the node's secrets away from child processes:
#   crane_prctl.so  NIF that marks the BEAM non-dumpable (crane_prctl.c)
#   crane-fence     launcher that runs a command inside a Landlock domain
#                   that cannot ptrace anything outside it (crane_fence.c)
# Built in the Containerfile builder stage; outputs land in priv/native/
# (git-ignored) and travel with the release's priv dir. ERL_ROOT/ERTS_INCLUDE
# locate erl_nif.h and can be overridden. -Werror is deliberate: a warning
# in security code should break the build.
ERL_ROOT ?= $(shell erl -noshell -eval 'io:format("~s", [code:root_dir()])' -s init stop)
ERTS_INCLUDE ?= $(ERL_ROOT)/usr/include
OUT := ../priv/native
CFLAGS ?= -O2 -Wall -Wextra -Werror

all: $(OUT)/crane_prctl.so $(OUT)/crane-fence

$(OUT)/crane_prctl.so: crane_prctl.c
	mkdir -p $(OUT)
	$(CC) $(CFLAGS) -fPIC -shared -I$(ERTS_INCLUDE) -o $@ $<

$(OUT)/crane-fence: crane_fence.c
	mkdir -p $(OUT)
	$(CC) $(CFLAGS) -o $@ $<

clean:
	rm -f $(OUT)/crane_prctl.so $(OUT)/crane-fence

.PHONY: all clean
