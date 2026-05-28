-- #################################################################################################
-- # << NEORV32 CPU - Memory Management Unit >>                                                    #
-- # ********************************************************************************************* #
-- # Providing *minimal* memory protection, memory virtualization and memory paging support. The   #
-- # page table entry layout is compatible to the RISC-V "Sv32" virtual memory specification. The  #
-- # MMU's PTE storage uses separated direct-mapped TLBs for instruction and data translations.    #
-- # Note that this MMU does NOT support any kind of hardware page walking.                        #
-- # ********************************************************************************************* #
-- # BSD 3-Clause License                                                                          #
-- #                                                                                               #
-- # The NEORV32 RISC-V Processor, https://github.com/stnolting/neorv32                            #
-- # Copyright (c) 2024, Stephan Nolting. All rights reserved.                                     #
-- #                                                                                               #
-- # Redistribution and use in source and binary forms, with or without modification, are          #
-- # permitted provided that the following conditions are met:                                     #
-- #                                                                                               #
-- # 1. Redistributions of source code must retain the above copyright notice, this list of        #
-- #    conditions and the following disclaimer.                                                   #
-- #                                                                                               #
-- # 2. Redistributions in binary form must reproduce the above copyright notice, this list of     #
-- #    conditions and the following disclaimer in the documentation and/or other materials        #
-- #    provided with the distribution.                                                            #
-- #                                                                                               #
-- # 3. Neither the name of the copyright holder nor the names of its contributors may be used to  #
-- #    endorse or promote products derived from this software without specific prior written      #
-- #    permission.                                                                                #
-- #                                                                                               #
-- # THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND ANY EXPRESS   #
-- # OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF               #
-- # MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE    #
-- # COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL,     #
-- # EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE #
-- # GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED    #
-- # AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING     #
-- # NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED  #
-- # OF THE POSSIBILITY OF SUCH DAMAGE.                                                            #
-- #################################################################################################

-- MMU page walking procedure (Sv32):
-- * Note about ASID support: We only have one cache set, so let's just evict the entire cacheon ASID change
-- * $satp-temp = $satp, i=1
-- * read memory[$satp-temp*PAGESIZE + VPN[i] * 4]								-- lock bus, try do to do the other stuff ASAP
-- 	* check valid bit -> fault
-- 	* if r=0 and x=0 -> Set internal $satp-temp to pte.ADDR, i--, and go back to step 1
-- 	* if i != 0 -> 4MB-superpage (Same on Sv32, special handling in TLB)
-- 	* match r/w/x bits with exec type -> fault
-- 	* todo: shadow stack -> fault
-- 	* check u-bit against PRIV (and SUM and MXR fields in mstatus) -> fault
-- 	* if (read and pte.a=0) or (write and pte.d=0)						-- simplified routine here because we locked the bus
-- 		* set pte.a='1', pte.d='1' if write;  then issue writeback to mem
-- 	* unlock bus
-- * PHYSICAL = [pte.ppn][va.offset]

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

library neorv32;
use neorv32.neorv32_package.all;

entity neorv32_cpu_mmu_channel is
  generic(
    MMU_TLB_SIZE : natural range 2 to 1024 -- number of TLB entries, has to be a power of 2, min 2
  );
  port(
    -- global control --
    clk_i       : in  std_ulogic;       -- global clock, rising edge
    rstn_i      : in  std_ulogic;       -- global reset, low-active, async
    -- CSR interface --
    ctrl_i      : in  ctrl_bus_t;       -- main control bus
    csr_rdata_o : out std_ulogic_vector(31 downto 0); -- read data
    -- bus interfaces --
    bus_req_i   : in  bus_req_t;        -- virtual bus access request
    bus_rsp_o   : out bus_rsp_t;        -- virtual bus access response
    bus_req_o   : out bus_req_t;        -- physical bus access request
    bus_rsp_i   : in  bus_rsp_t;        -- physical bus access response
    -- page faults --
    fault_i_o   : out std_ulogic;       -- instruction page fault
    fault_l_o   : out std_ulogic;       -- load page fault
    fault_s_o   : out std_ulogic        -- store page fault
  );
end neorv32_cpu_mmu_channel;

architecture neorv32_cpu_mmu_rtl of neorv32_cpu_mmu_channel is
  constant mmu_va_vpn_lsb_c         : integer_vector(0 to 1) := (12, 22); -- virtual page number least significant bit
  constant mmu_va_vpn_msb_c         : integer_vector(0 to 1) := (21, 31); -- virtual page number most significant bit
  constant mmu_va_page_offset_lsb_c : integer                := 0; -- page offset least significant bit
  constant mmu_va_page_offset_msb_c : integer                := 11; -- page offset most significant bit

  constant mmu_pte_ppn_lsb_c : integer_vector(0 to 1) := (10, 20); -- page table entry physical page number bits
  constant mmu_pte_ppn_msb_c : integer_vector(0 to 1) := (19, 31); -- page table entry physical page number bits
  constant mmu_pte_flag_v_c  : integer                := 0; -- page table entry valid flag bit
  constant mmu_pte_flag_r_c  : integer                := 1; -- page table entry readable flag bit
  constant mmu_pte_flag_w_c  : integer                := 2; -- page table entry writable flag bit
  constant mmu_pte_flag_x_c  : integer                := 3; -- page table entry executable flag bit
  constant mmu_pte_flag_u_c  : integer                := 4; -- page table entry user flag bit
  constant mmu_pte_flag_g_c  : integer                := 5; -- page table entry global flag bit
  constant mmu_pte_flag_a_c  : integer                := 6; -- page table entry accessed flag bit
  constant mmu_pte_flag_d_c  : integer                := 7; -- page table entry dirty flag bit

  alias va  : std_ulogic_vector(31 downto 0) is bus_req_i.addr;
  alias pte : std_ulogic_vector(31 downto 0) is bus_rsp_i.data;

  type   state_t is (IDLE, REQUEST_PTE, UPDATE_PTE, TRANSLATE);
  signal state   : state_t;

  signal superpage      : std_ulogic;   -- set if the current page table walk ended in a superpage entry
  signal page_found_stb : std_ulogic;   -- set if we found a valid page table entry for the current access (resolved address in on bus)

begin
  -- MMU implementation is currently not available, so just pass through the virtual addresses and disable paging --
  csr_rdata_o <= (others => '0');
  fault_i_o   <= '0';
  fault_l_o   <= '0';
  fault_s_o   <= '0';

  page_table_walker : process(rstn_i, clk_i) is
    variable fault       : std_ulogic;  -- set if fault occurred in the cuurrent clock cycle
    variable branch_node : std_ulogic;  -- set if the current PTE is a non-leaf entry, meaning we have to continue walking down the page table levels
    variable i           : integer range 0 to 1; -- register, page table walk level index (0 or 1 for Sv32)
    variable updated_pte : std_ulogic_vector(31 downto 0); -- updated PTE with A/D bits set if needed
    variable pa          : std_ulogic_vector(31 downto 0); -- register, resolved physical address
  begin
    if rstn_i = '0' then
      bus_req_o.stb   <= '0';
      bus_req_o.lock  <= '0';
      bus_req_o.rw    <= '-';
      bus_req_o.addr  <= (others => '-');
      bus_req_o.data  <= (others => '-');
      bus_req_o.meta  <= (others => '-');
      bus_req_o.ben   <= (others => '-');
      bus_req_o.amo   <= '-';
      bus_req_o.amoop <= (others => '-');
      bus_req_o.burst <= '-';

      fault_i_o <= '0';
      fault_l_o <= '0';
      fault_s_o <= '0';

      state <= IDLE;
      i     := 1;

      page_found_stb <= '0';
      superpage      <= '0';
      pa             := (others => '-');

    elsif rising_edge(clk_i) then
      fault          := '0';
      bus_req_o.stb  <= '0';
      page_found_stb <= '0';

      fault_i_o <= '0';
      fault_l_o <= '0';
      fault_s_o <= '0';

      case state is
        when IDLE =>
          if bus_req_i.stb = '1' then   -- TODO: after implementing the TLB, we need to only start the page table walk if we missed in the TLB, not on every access
            state <= REQUEST_PTE;

            i               := 1;
            bus_req_o.addr  <= ctrl_i.mmu_ppn(ctrl_i.mmu_ppn'high - 2 downto ctrl_i.mmu_ppn'low) & va(mmu_va_vpn_msb_c(i) downto mmu_va_vpn_lsb_c(i)) & "00"; -- fetch PTE from page table base address (we only support 32-bit physical addresses, so cut off the top two bits) + page offset * 4 (size of PTE)
            bus_req_o.lock  <= '1';     -- lock bus to perform a RMW operation to set the A and D bits atomically (technically, we only need this for leaf nodes, but if we encounter a superpage, we need this first transaction to already be locked)
            bus_req_o.rw    <= '0';     -- read
            bus_req_o.stb   <= '1';
            bus_req_o.meta  <= bus_req_i.meta; -- pass through meta bits (e.g. for debug accesses)
            bus_req_o.ben   <= (others => '1'); -- we always want to read/write the full 32-bit PTE, so set all byte enable bits
            bus_req_o.amo   <= '0';
            bus_req_o.amoop <= (others => '-');
            bus_req_o.burst <= '0';
          end if;

        when REQUEST_PTE =>
          if bus_rsp_i.err = '1' then
            fault := '1';               -- Invalid PTE address or other bus error while fetching PTE -> page fault
          end if;
          if bus_rsp_i.ack = '1' then
            fault       := not pte(mmu_pte_flag_v_c); -- valid bit not set -> page fault
            branch_node := not pte(mmu_pte_flag_r_c) and not pte(mmu_pte_flag_x_c); -- non-leaf PTE if R=0 and X=0

            if branch_node then         -- non-leaf PTE, next level page table
              if i = 0 then
                fault := '1';           -- Lowest possible level must be a leaf PTE, it's not -> page fault
              else
                i              := i - 1; -- next level page table
                state          <= REQUEST_PTE;
                bus_req_o.addr <= pte(mmu_pte_ppn_msb_c(1) - 2 downto mmu_pte_ppn_lsb_c(0)) & va(mmu_va_vpn_msb_c(i) downto mmu_va_vpn_lsb_c(i)) & "00"; -- fetch PTE from page table base address (we only support 32-bit physical addresses, so cut off the top two bits)
                bus_req_o.rw   <= '0';  -- read
                bus_req_o.stb  <= '1';
              end if;

            else                        -- leaf PTE, can determine physical address now
              if i /= 0 then            -- superpage
                superpage <= '1';
                if or(pte(mmu_pte_ppn_msb_c(0) downto mmu_pte_ppn_lsb_c(0))) then
                  fault := '1';         -- superpage PTE must not have any bits set in the lower PPN field -> page fault
                end if;
              else
                superpage <= '0';
              end if;

              -- check R/W/X bits against access type
              if (bus_req_i.meta(bus_req_meta_instr_c) = '1') then -- instruction fetch
                if pte(mmu_pte_flag_x_c) = '0' then
                  fault := '1';         -- instruction fetch access but page not executable -> page fault
                end if;
              else                      -- data access
                if (pte(mmu_pte_flag_r_c) = '0') then
                  fault := '1';         -- regardless of read or write, page must be readable -> page fault
                end if;
                if (bus_req_i.rw = '1' and pte(mmu_pte_flag_w_c) = '0') then
                  fault := '1';         -- write access but page not writable -> page fault
                end if;
              end if;

              -- check U bit against privilege level
              if pte(mmu_pte_flag_u_c) = '0' and ctrl_i.cpu_priv /= USER then
                fault := '1';           -- user mode access to supervisor page -> page fault
              end if;

              -- We got our physical address, so let's assemble that
              pa := pte(mmu_pte_ppn_msb_c(1) - 2 downto mmu_pte_ppn_lsb_c(0)) & va(mmu_va_page_offset_msb_c downto mmu_va_page_offset_lsb_c); -- physical address = PPN from PTE + page offset from virtual address

              -- set A/D bits if not yet set (we locked the bus, so we don't have to fetch the PTE again as it couldn't have been modified in between)
              if pte(mmu_pte_flag_a_c) = '0' or (bus_req_i.rw = '1' and pte(mmu_pte_flag_d_c) = '0') then
                updated_pte                   := pte;
                updated_pte(mmu_pte_flag_a_c) := '1'; -- set accessed bit
                if bus_req_i.rw = '1' then
                  updated_pte(mmu_pte_flag_d_c) := '1'; -- set dirty bit if it's a write access
                end if;
                bus_req_o.data <= updated_pte;
                bus_req_o.rw   <= '1';  -- write
                bus_req_o.stb  <= '1';

                state <= UPDATE_PTE;

              else                      -- no need to update PTE, we can just proceed with the access
                bus_req_o      <= bus_req_i; -- pass through all fields other than addr from the original request, and strobe again
                bus_req_o.addr <= pa;
                bus_req_o.stb  <= '1';
                state          <= TRANSLATE;
              end if;
            end if;
          end if;

        when UPDATE_PTE =>              -- Wait for the PTE update to complete before we proceed with the access
          if bus_rsp_i.err = '1' then
            fault := '1';               -- if we failed to update the PTE, we have to assume something went wrong and fault the access to be safe
          end if;
          if bus_rsp_i.ack = '1' then
            bus_req_o      <= bus_req_i; -- pass through all fields other than addr from the original request, and strobe again
            bus_req_o.addr <= pa;
            bus_req_o.stb  <= '1';
            state          <= TRANSLATE;
          end if;

        when TRANSLATE =>
          if bus_rsp_i.ack or bus_rsp_i.err then
            state <= IDLE;
          end if;
      end case;

      -- Any fault anywhere means abort the access, don't process anything that was just set up, raise the appropriate page fault exception, free the bus, and return to idle state
      if fault = '1' then
        if bus_req_i.rw = '1' then
          fault_s_o <= '1';             -- store page fault
        elsif bus_req_i.rw = '0' and bus_req_i.meta(bus_req_meta_instr_c) = '1' then
          fault_i_o <= '1';             -- instruction page fault
        else
          fault_l_o <= '1';             -- load page fault
        end if;

        bus_req_o.stb  <= '0';          -- Make sure no change is committed to memory
        bus_req_o.lock <= '0';          -- Free bus again
        page_found_stb <= '0';          -- make sure we don't commit anything to the TLB

        state <= IDLE;
      end if;
    end if;
  end process page_table_walker;

  bus_rsp_o.data <= bus_rsp_i.data;
  bus_rsp_o.ack  <= bus_rsp_i.ack when state = TRANSLATE else '0'; -- only forward the response from the memory access, not the PTE fetch/write transactions
  bus_rsp_o.err  <= bus_rsp_i.err when state = TRANSLATE else '0'; -- only forward the response from the memory access, not the PTE fetch/write transactions
end architecture neorv32_cpu_mmu_rtl;
