# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Sealed.Vault do
  @moduledoc """
  The test host's vault, in one of the two ways a host seals (`style/1`):

    * `:vault`, a host that gives `ash_cloak` a vault with a key and does nothing else;
    * `:change`, a host with a key for each subject. Its vault cannot encrypt, since it has no
      record in hand, and raises; the host's own change seals each argument first
      (`AshAgent.Test.Sealed.SealArguments`).

  A value whose key is destroyed (`destroy_key/0`) opens as `:erased`.
  """

  @key :crypto.hash(:sha256, "SYNTHETIC: the test host's key")
  @destroyed {__MODULE__, :destroyed}

  def resolve(_resource, _context), do: __MODULE__

  def style, do: Application.get_env(:ash_agent, __MODULE__, :vault)
  def style(style), do: Application.put_env(:ash_agent, __MODULE__, style)

  def destroy_key, do: :persistent_term.put(@destroyed, true)

  def restore do
    :persistent_term.erase(@destroyed)
    Application.delete_env(:ash_agent, __MODULE__)
  end

  def encrypt!(plain) do
    if style() == :change,
      do: raise("this vault has no key: the host's change seals the value with its subject's"),
      else: seal(plain)
  end

  @doc "Seals `plain`, for the vault and for the host's change."
  def seal(plain) do
    iv = :crypto.strong_rand_bytes(12)
    {cipher, tag} = :crypto.crypto_one_time_aead(:aes_256_gcm, @key, iv, plain, "", true)
    iv <> tag <> cipher
  end

  def decrypt!(<<iv::binary-12, tag::binary-16, cipher::binary>>) do
    if :persistent_term.get(@destroyed, false),
      do: :erlang.term_to_binary(:erased),
      else: :crypto.crypto_one_time_aead(:aes_256_gcm, @key, iv, cipher, "", tag, false)
  end
end
