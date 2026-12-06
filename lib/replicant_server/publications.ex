defmodule ReplicantServer.Publications do
  @moduledoc """
  Publications: read-only copies, changed only by these functions (never by
  `upload`). They reach clients only through collections.
  """

  import Ecto.Query
  alias ReplicantServer.{Collections, Documents, Repo, Scopes}
  alias ReplicantServer.Documents.Document

  def create_curated(attrs) do
    attrs = Map.put_new_lazy(attrs, :id, &Ecto.UUID.generate/0)

    Documents.run_write(fn ->
      with {:ok, pub, _events} <- Documents.do_insert_publication(attrs) do
        Collections.do_add(Collections.curated(), pub)
      end
    end)
  end

  def unpublish_any(publication_id) do
    Documents.run_write(fn ->
      case Documents.lock_document(publication_id) do
        %Document{read_only: true, deleted_at: nil} = pub -> Documents.soft_delete(pub, %{})
        _ -> {:error, :not_found}
      end
    end)
  end

  @doc """
  Publishes a read-only copy of a source document the caller owns. The
  publication starts outside every scope: it gets a seq but no feed event,
  and is readable (feed or `get_document`) only after `Collections.add/2`.
  """
  def publish(user_id, source_doc_id) do
    Documents.run_write(fn ->
      case Documents.lock_document(source_doc_id) do
        %Document{user_id: ^user_id, read_only: false, deleted_at: nil} = source ->
          Documents.do_insert_publication(%{
            id: Ecto.UUID.generate(),
            content: source.content,
            author_id: user_id,
            author_name: source.author_name,
            source_doc_id: source.id,
            source_revision: source.seq
          })

        _ ->
          {:error, :not_found}
      end
    end)
  end

  @doc """
  Refreshes a publication with its source document's current content. Emits
  an upsert in every collection scope the publication already belongs to.
  """
  def publish_update(user_id, publication_id) do
    Documents.run_write(fn ->
      with {:ok, pub} <- lock_own_publication(user_id, publication_id),
           {:ok, pub} <- not_follower(pub),
           {:ok, source} <- live_source(pub, user_id) do
        Documents.write_content(pub, source.content, %{}, %{source_revision: source.seq})
      end
    end)
  end

  @doc """
  Gets or creates the one live following publication of a source the caller
  owns. A new one is private and outside every scope, like `publish/2`. A
  frozen one is refreshed from the source and unfrozen, which emits an upsert
  in its collection scopes.
  """
  def follow(user_id, source_doc_id) do
    Documents.run_write(fn ->
      case Documents.lock_document(source_doc_id) do
        %Document{user_id: ^user_id, read_only: false, deleted_at: nil} = source ->
          case lock_follower(source.id) do
            nil ->
              Documents.do_insert_publication(%{
                id: Ecto.UUID.generate(),
                content: source.content,
                author_id: user_id,
                author_name: source.author_name,
                source_doc_id: source.id,
                source_revision: source.seq,
                follows_source: true,
                visibility: "private"
              })

            %Document{frozen_at: nil} = pub ->
              {:ok, pub, []}

            pub ->
              Documents.write_content(pub, source.content, %{}, %{
                frozen_at: nil,
                source_revision: source.seq
              })
          end

        _ ->
          {:error, :not_found}
      end
    end)
  end

  @doc """
  Freezes a following publication the caller authored, so it no longer follows
  its source. A plain publication returns `{:error, :not_found}`. Emits an
  upsert in every collection scope it belongs to.
  """
  def freeze(user_id, publication_id) do
    Documents.run_write(fn ->
      with {:ok, pub} <- lock_own_publication(user_id, publication_id),
           {:ok, pub} <- follower(pub) do
        do_freeze(pub)
      end
    end)
  end

  @doc false
  def do_freeze(%Document{frozen_at: nil} = pub),
    do: Documents.write_content(pub, pub.content, %{}, %{frozen_at: DateTime.utc_now()})

  def do_freeze(%Document{} = pub), do: {:ok, pub, []}

  @doc false
  def do_update_followers(%Document{} = source) do
    with_live_follower(source, fn pub ->
      Documents.write_content(pub, source.content, %{}, %{source_revision: source.seq})
    end)
  end

  @doc false
  def do_freeze_followers(%Document{} = source), do: with_live_follower(source, &do_freeze/1)

  # Needs the source row locked first; the follower's events carry the follower.
  defp with_live_follower(source, write) do
    case lock_follower(source.id) do
      %Document{frozen_at: nil} = pub ->
        case write.(pub) do
          {:ok, updated, events} -> Enum.map(events, &%{&1 | doc: updated})
          {:error, reason} -> Repo.rollback({:error, reason})
        end

      _ ->
        []
    end
  end

  @doc """
  Soft-deletes a publication the caller authored. Emits a delete in every
  collection scope it belongs to and drops its collection memberships.
  """
  def unpublish(user_id, publication_id) do
    Documents.run_write(fn ->
      with {:ok, pub} <- lock_own_publication(user_id, publication_id) do
        Documents.soft_delete(pub, %{})
      end
    end)
  end

  @doc """
  Copies a live publication the user can read into a new editable document in
  their own scope, linked to the publication through `derived_from`. It only
  reads the publication, so it takes no lock on it.
  """
  def copy_to_user(user_id, publication_id) do
    Documents.run_write(fn ->
      with {:ok, id} <- Ecto.UUID.cast(publication_id),
           %Document{read_only: true, deleted_at: nil} = pub <- Documents.get_document(id),
           true <- Scopes.readable_publication?(pub.id, user_id) do
        Documents.do_create(
          user_id,
          %{
            id: Ecto.UUID.generate(),
            content: pub.content,
            derived_from: pub.id,
            provenance: %{"copied_from" => pub.id, "source_author_id" => pub.author_id}
          },
          %{}
        )
      else
        _ -> {:error, :not_found}
      end
    end)
  end

  defp lock_own_publication(user_id, publication_id) do
    case Documents.lock_document(publication_id) do
      %Document{read_only: true, deleted_at: nil, author_id: ^user_id} = pub -> {:ok, pub}
      %Document{read_only: true, deleted_at: nil} -> {:error, :forbidden}
      _ -> {:error, :not_found}
    end
  end

  # Followers change only through follow/freeze and their source's writes.
  defp follower(%Document{follows_source: true} = pub), do: {:ok, pub}
  defp follower(_pub), do: {:error, :not_found}

  defp not_follower(%Document{follows_source: true}), do: {:error, :not_found}
  defp not_follower(pub), do: {:ok, pub}

  defp lock_follower(source_id) do
    Repo.one(
      from d in Document,
        where: d.source_doc_id == ^source_id and d.follows_source and is_nil(d.deleted_at),
        lock: "FOR UPDATE"
    )
  end

  defp live_source(%Document{source_doc_id: nil}, _user_id), do: {:error, :not_found}

  defp live_source(%Document{source_doc_id: source_id}, user_id) do
    case Documents.get_document(source_id) do
      %Document{user_id: ^user_id, deleted_at: nil} = source -> {:ok, source}
      _ -> {:error, :not_found}
    end
  end
end
